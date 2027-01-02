//! One poller per RNIC. Each has its own QPs, CQ and buffers. An error or
//! an interval without peer traffic invalidates the whole comparison.
const std = @import("std");

pub const max_streams = 64;

/// What the threads of a round share, and how they start and wait.
/// round_trace.zig has another one, which writes down each access.
const Threads = struct {
    const Value = std.atomic.Value;
    const Thread = std.Thread;

    fn spawn(comptime function: anytype, args: anytype) !Thread {
        return Thread.spawn(.{}, function, args);
    }
    fn join(thread: Thread) void {
        thread.join();
    }
    fn yield() void {
        Thread.yield() catch {};
    }
};

// Single writer per cache line. Other workers only sample the counters
// between blocks, outside the timed WRITEs.
pub const Progress = ProgressIn(Threads);

fn ProgressIn(comptime Env: type) type {
    return struct {
        count: Env.Value(usize) align(64) = .init(0),

        pub fn completed(self: *@This()) void {
            self.count.store(self.count.load(.monotonic) +% 1, .release);
        }
    };
}

const Group = GroupIn(Threads);

/// The threads of a round. specs/Hostping/CollectiveRound has a model of `run`, `drive` and
/// `rendezvous`, with proofs: change it with them.
pub fn GroupIn(comptime Env: type) type {
    return struct {
        ready: Env.Value(usize) = .init(0),
        primed: Env.Value(usize) = .init(0),
        done: Env.Value(usize) = .init(0),
        failed: Env.Value(bool) = .init(false),
        progress: [max_streams]ProgressIn(Env) = @splat(.{}),
        count: usize,

        const Self = @This();

        fn worker(self: *Self, index: usize, stream: anytype) void {
            self.drive(index, stream) catch |err| {
                stream.fail(err);
                self.failed.store(true, .release);
            };
        }

        fn rendezvous(self: *Self, counter: *Env.Value(usize)) bool {
            _ = counter.fetchAdd(1, .acq_rel);
            while (counter.load(.acquire) != self.count) {
                if (self.failed.load(.acquire)) return false;
                Env.yield();
            }
            return !self.failed.load(.acquire);
        }

        fn drive(self: *Self, index: usize, stream: anytype) !void {
            stream.warm();
            if (!self.rendezvous(&self.ready)) return;
            const mine = &self.progress[index];
            // Force first use (including any lazy setup) on every path
            // before taking a single sample.
            stream.start = try stream.now();
            try stream.pair(null, mine);
            if (!self.rendezvous(&self.primed)) return;
            stream.start = try stream.now();

            // A poller can be descheduled just after recording its start, or
            // halfway through. Require completed WRITEs from each peer during
            // every block. Use up to eight evenly sized blocks; for a short
            // run keep at least 16 pairs together when possible.
            const blocks = blocksOf(stream.iters);
            var before: [max_streams]usize = undefined;
            var i: usize = 0;
            for (0..blocks) |block| {
                for (self.progress[0..self.count], 0..) |*p, j| before[j] = p.count.load(.acquire);
                const end = (block + 1) * stream.iters / blocks;
                while (i < end) : (i += 1) {
                    if (self.failed.load(.acquire)) return;
                    try stream.pair(i, mine);
                }
                for (self.progress[0..self.count], 0..) |*p, j| {
                    if (j != index and p.count.load(.acquire) == before[j]) return error.InsufficientOverlap;
                }
            }
            stream.end = try stream.now();
            _ = self.done.fetchAdd(1, .acq_rel);
            // Keep offering the same load through the slowest sampling window.
            while (self.done.load(.acquire) != self.count and !self.failed.load(.acquire)) {
                try stream.pair(null, mine);
            }
        }

        pub fn run(self: *Self, streams: anytype) !void {
            var threads: [max_streams]Env.Thread = undefined;
            for (streams, 0..) |*s, i| {
                threads[i] = Env.spawn(worker, .{ self, i, s }) catch |err| {
                    self.failed.store(true, .release);
                    for (threads[0..i]) |t| Env.join(t);
                    return err;
                };
            }
            for (threads[0..streams.len]) |t| Env.join(t);
            if (self.failed.load(.acquire)) return error.StreamFailed;
        }
    };
}

pub fn blocksOf(iters: usize) usize {
    return @min(8, @max(1, iters / 16));
}

pub fn run(streams: anytype) !void {
    if (streams.len < 2 or streams.len > max_streams) return error.StreamCount;
    var group: Group = .{ .count = streams.len };
    try group.run(streams);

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
