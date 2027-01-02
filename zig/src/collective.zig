//! One poller per RNIC. Each has its own QPs, CQ and buffers. An error or
//! an interval without peer traffic invalidates the whole comparison.
const std = @import("std");

pub const max_streams = 64;

// Single writer per cache line. Other workers only sample the counters
// between blocks, outside the timed WRITEs.
pub const Progress = struct {
    count: std.atomic.Value(usize) align(64) = .init(0),

    pub fn completed(self: *Progress) void {
        self.count.store(self.count.load(.monotonic) +% 1, .release);
    }
};

/// Where a stream is between two of its steps. lean/Hostping/Collective has the
/// same places.
pub const At = enum { at_ready, priming, at_primed, snapshot, sampling, writing, checking, tail, tail_writing, failing, exited };

/// The hooks of collective_trace.zig, which records rounds for the model. Any
/// other stream type has no `Hooks`, and then none of the calls below exists.
fn Hooks(comptime Stream: type) type {
    return if (@hasDecl(Stream, "Hooks")) Stream.Hooks else struct {
        const spawn = std.Thread.spawn;
        inline fn step(_: *Stream, _: *const Group, _: At) void {}
        inline fn wait(_: *Stream) void {}
        inline fn enter(_: *Stream) void {}
        inline fn spawned(_: []Stream, _: *const Group, _: bool) void {}
    };
}

pub const Group = struct {
    ready: std.atomic.Value(usize) = .init(0),
    primed: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    progress: [max_streams]Progress = @splat(.{}),
    count: usize,

    fn worker(self: *Group, index: usize, stream: anytype) void {
        const hooks = Hooks(std.meta.Child(@TypeOf(stream)));
        hooks.enter(stream);
        self.drive(index, stream) catch |err| {
            hooks.step(stream, self, .failing);
            stream.fail(err);
            self.failed.store(true, .release);
        };
        hooks.step(stream, self, .exited);
    }

    fn rendezvous(self: *Group, counter: *std.atomic.Value(usize), stream: anytype, at: At) bool {
        const hooks = Hooks(std.meta.Child(@TypeOf(stream)));
        _ = counter.fetchAdd(1, .acq_rel);
        hooks.step(stream, self, at);
        while (counter.load(.acquire) != self.count) {
            if (self.failed.load(.acquire)) return false;
            std.Thread.yield() catch {};
            hooks.wait(stream);
        }
        return !self.failed.load(.acquire);
    }

    fn drive(self: *Group, index: usize, stream: anytype) !void {
        const hooks = Hooks(std.meta.Child(@TypeOf(stream)));
        stream.warm();
        if (!self.rendezvous(&self.ready, stream, .at_ready)) return;
        hooks.step(stream, self, .priming);
        const mine = &self.progress[index];
        // Force first use (including any lazy setup) on every path
        // before taking a single sample.
        stream.start = try stream.now();
        try stream.pair(null, mine);
        if (!self.rendezvous(&self.primed, stream, .at_primed)) return;
        hooks.step(stream, self, .snapshot);
        stream.start = try stream.now();

        // A poller can be descheduled just after recording its start, or
        // halfway through. Require completed WRITEs from each peer during
        // every block. Use up to eight evenly sized blocks; for a short
        // run keep at least 16 pairs together when possible.
        const blocks = @min(8, @max(1, stream.iters / 16));
        var before: [max_streams]usize = undefined;
        var i: usize = 0;
        for (0..blocks) |block| {
            for (self.progress[0..self.count], 0..) |*p, j| before[j] = p.count.load(.acquire);
            hooks.step(stream, self, .sampling);
            const end = (block + 1) * stream.iters / blocks;
            while (i < end) : (i += 1) {
                if (self.failed.load(.acquire)) return;
                hooks.step(stream, self, .writing);
                try stream.pair(i, mine);
                hooks.step(stream, self, if (i + 1 < end) .sampling else .checking);
            }
            for (self.progress[0..self.count], 0..) |*p, j| {
                if (j != index and p.count.load(.acquire) == before[j]) return error.InsufficientOverlap;
            }
            if (block + 1 < blocks) hooks.step(stream, self, .snapshot);
        }
        stream.end = try stream.now();
        _ = self.done.fetchAdd(1, .acq_rel);
        hooks.step(stream, self, .tail);
        // Keep offering the same load through the slowest sampling window.
        while (self.done.load(.acquire) != self.count and !self.failed.load(.acquire)) {
            hooks.step(stream, self, .tail_writing);
            try stream.pair(null, mine);
            hooks.step(stream, self, .tail);
        }
    }
};

pub fn run(streams: anytype) !void {
    if (streams.len < 2 or streams.len > max_streams) return error.StreamCount;
    var group: Group = .{ .count = streams.len };
    var threads: [max_streams]std.Thread = undefined;
    const hooks = Hooks(std.meta.Elem(@TypeOf(streams)));
    for (streams, 0..) |*s, i| {
        threads[i] = hooks.spawn(.{}, Group.worker, .{ &group, i, s }) catch |err| {
            group.failed.store(true, .release);
            hooks.spawned(streams, &group, false);
            for (threads[0..i]) |t| t.join();
            return err;
        };
        hooks.spawned(streams, &group, true);
    }
    for (threads[0..streams.len]) |t| t.join();
    if (group.failed.load(.acquire)) return error.StreamFailed;

    var latest: u64 = 0;
    for (streams) |s| latest = @max(latest, s.start);
    for (streams) |s| {
        if (latest >= s.start + (s.end - s.start) / 2) return error.StartSkew;
    }
}

// An individual WRITE failure carries its own path. A healthy sender
// waiting on that path can also hit the round deadline or miss progress.
pub fn failure(streams: anytype, fallback: anyerror, failed: *usize) anyerror {
    failed.* = streams.len;
    var global = fallback;
    for (streams, 0..) |*s, i| {
        const cause = s.failure orelse continue;
        switch (cause) {
            error.InsufficientOverlap, error.RoundTimeout => global = cause,
            else => {
                failed.* = i;
                return cause;
            },
        }
    }
    return global;
}

const Counter = std.atomic.Value(usize);
const Fake = struct {
    warmed: *Counter,
    iters: usize = 3,
    samples: usize = 0,
    start: u64 = 0,
    end: u64 = 0,
    offset: u64 = 0,
    broken: bool = false,
    stop_on_tail: bool = false,
    failure: ?anyerror = null,
    // Test-only barriers keep two instant fake writers in the same block.
    entered: ?*Counter = null,
    sent: ?*Counter = null,
    peer: ?*Progress = null,
    stall_at: usize = 0,

    fn warm(self: *Fake) void {
        _ = self.warmed.fetchAdd(1, .monotonic);
    }

    fn now(self: *Fake) !u64 {
        return self.offset + if (self.samples == 0) @as(u64, 10) else 100;
    }

    fn meet(c: *Counter) void {
        _ = c.fetchAdd(1, .acq_rel);
        while (c.load(.acquire) != 2) std.Thread.yield() catch {};
    }

    fn pair(self: *Fake, index: ?usize, progress: *Progress) !void {
        if (self.warmed.load(.monotonic) != 2) return error.EarlyWrite;
        if (self.broken) return error.Write;
        if (self.stop_on_tail and self.samples == self.iters) return error.Tail;
        if (index) |i| {
            if (self.samples != i) return error.Sample;
            if (i == 0) if (self.entered) |c| meet(c);
            if (i < self.stall_at) self.peer.?.completed();
            self.samples += 1;
        }
        progress.completed();
        if (index == 0) if (self.sent) |c| meet(c);
    }

    fn fail(self: *Fake, err: anyerror) void {
        self.failure = err;
    }
};

test "all warm-ups precede sampling, skew and a failed primer invalidate the round" {
    for (0..3) |i| {
        var warmed = Counter.init(0);
        var entered = Counter.init(0);
        var sent = Counter.init(0);
        const f: Fake = .{ .warmed = &warmed, .entered = &entered, .sent = &sent };
        var streams = [_]Fake{ f, f };
        switch (i) {
            0 => {
                try run(&streams);
                for (streams) |s| try std.testing.expectEqual(s.iters, s.samples);
            },
            1 => {
                streams[1].offset = 60;
                try std.testing.expectError(error.StartSkew, run(&streams));
            },
            else => {
                streams[1].broken = true;
                try std.testing.expectError(error.StreamFailed, run(&streams));
                try std.testing.expectEqual(error.Write, streams[1].failure.?);
                try std.testing.expectEqual(0, streams[0].samples);
            },
        }
    }
}

test "a peer that stops after the primer or during sampling invalidates the round" {
    for ([_]usize{ 0, 256, 512 }) |stall| {
        var warmed = Counter.init(1);
        var group: Group = .{ .count = 2, .ready = .init(1), .primed = .init(1) };
        var stream: Fake = .{ .warmed = &warmed, .iters = 512, .peer = &group.progress[1], .stall_at = stall, .stop_on_tail = true };
        if (stall < stream.iters) {
            try std.testing.expectError(error.InsufficientOverlap, group.drive(0, &stream));
            try std.testing.expectEqual(stall + 64, stream.samples);
        } else {
            try std.testing.expectError(error.Tail, group.drive(0, &stream));
            try std.testing.expectEqual(stream.iters, stream.samples);
        }
    }
}

test "round failure names no path and never masks a real WRITE failure" {
    var i: usize = 0;
    var streams = [_]struct { failure: ?anyerror }{ .{ .failure = null }, .{ .failure = null } };
    try std.testing.expect(failure(&streams, error.StartSkew, &i) == error.StartSkew and i == streams.len);
    streams[0].failure = error.RoundTimeout;
    try std.testing.expect(failure(&streams, error.StreamFailed, &i) == error.RoundTimeout and i == streams.len);
    streams[1].failure = error.Timeout;
    try std.testing.expect(failure(&streams, error.StreamFailed, &i) == error.Timeout and i == 1);
}
