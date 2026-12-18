//! One poller per RNIC. All streams have their own QPs, CQ and buffers
//! before the first thread starts. A setup or WRITE failure invalidates
//! the whole round, since removing one stream changes the load on the rest.
const std = @import("std");

pub const max_streams = 64;

const Group = struct {
    ready: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    count: usize,

    fn worker(self: *Group, stream: anytype) void {
        self.drive(stream) catch |err| {
            stream.fail(err);
            self.failed.store(true, .release);
        };
    }

    fn drive(self: *Group, stream: anytype) !void {
        stream.warm();
        _ = self.ready.fetchAdd(1, .acq_rel);
        while (self.ready.load(.acquire) != self.count) {
            if (self.failed.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        stream.start = try stream.now();
        for (0..stream.iters) |i| {
            if (self.failed.load(.acquire)) return;
            try stream.pair(i);
        }
        stream.end = try stream.now();
        _ = self.done.fetchAdd(1, .acq_rel);
        // Keep offering the same traffic until the slowest path has all
        // its samples. Otherwise a starved path finishes mostly solo.
        while (self.done.load(.acquire) != self.count and !self.failed.load(.acquire)) {
            try stream.pair(null);
        }
    }
};

pub fn run(streams: anytype) !void {
    if (streams.len < 2 or streams.len > max_streams) return error.StreamCount;
    var group: Group = .{ .count = streams.len };
    var threads: [max_streams]std.Thread = undefined;
    for (streams, 0..) |*s, i| {
        threads[i] = std.Thread.spawn(.{}, Group.worker, .{ &group, s }) catch |err| {
            group.failed.store(true, .release);
            for (threads[0..i]) |t| t.join();
            return err;
        };
    }
    for (threads[0..streams.len]) |t| t.join();
    if (group.failed.load(.acquire)) return error.StreamFailed;

    // A descheduled poller can miss the start even with the barrier.
    // Require every stream to have started by every sample window's midpoint.
    var latest: u64 = 0;
    for (streams) |s| latest = @max(latest, s.start);
    for (streams) |s| {
        if (latest >= s.start + (s.end - s.start) / 2) return error.StartSkew;
    }
}

const Fake = struct {
    warmed: *std.atomic.Value(usize),
    iters: usize = 3,
    samples: usize = 0,
    start: u64 = 0,
    end: u64 = 0,
    offset: u64 = 0,
    broken: bool = false,
    stop_on_tail: bool = false,
    failure: ?anyerror = null,

    fn warm(self: *Fake) void {
        _ = self.warmed.fetchAdd(1, .monotonic);
    }

    fn now(self: *Fake) !u64 {
        return self.offset + if (self.samples == 0) @as(u64, 10) else 100;
    }

    fn pair(self: *Fake, index: ?usize) !void {
        if (self.warmed.load(.monotonic) != 2) return error.EarlyWrite;
        if (self.broken) return error.Write;
        if (self.stop_on_tail and index == null) return error.Tail;
        if (index) |i| {
            if (self.samples != i) return error.Sample;
            self.samples += 1;
        }
    }

    fn fail(self: *Fake, err: anyerror) void {
        self.failure = err;
    }
};

test "all warm-ups precede sampling, skew and a failed worker invalidate the round" {
    var warmed = std.atomic.Value(usize).init(0);
    for (0..3) |i| {
        warmed.store(0, .monotonic);
        var streams = [_]Fake{ .{ .warmed = &warmed }, .{ .warmed = &warmed } };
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
            },
        }
    }
}

test "a fast stream keeps sending without overwriting its samples" {
    var warmed = std.atomic.Value(usize).init(1);
    var stream: Fake = .{ .warmed = &warmed, .stop_on_tail = true };
    // The second stream is ready but still sampling.
    var group: Group = .{ .count = 2, .ready = .init(1) };
    try std.testing.expectError(error.Tail, group.drive(&stream));
    try std.testing.expectEqual(stream.iters, stream.samples);
}
