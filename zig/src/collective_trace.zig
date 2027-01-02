//! Records rounds of the real collective.run for the formal model: one line of
//! JSON per step, which the Lean program `replay` runs through the transition
//! function that the theorems are about (lean/README.md).
//!
//! The threads are real, but only one of them runs at a time, and a seed says
//! which. So a seed gives the same round every time. Two things are faked: the
//! WRITEs, and the clock.
const std = @import("std");
const collective = @import("collective.zig");

const max_streams = 4;

/// What one round is like.
const Round = struct {
    streams: usize,
    iters: usize,
    /// The thread that cannot be started, if any.
    spawn_fails: ?usize = null,
    /// One WRITE in this many fails. 0: none does.
    write_fails: u64 = 0,
    /// Of 8 turns, those that stay with the thread that had the last one. Many of
    /// them starve the others, so that blocks lack overlap.
    sticky: u64 = 0,
};

const Trace = struct {
    round: Round,
    out: *std.Io.Writer,
    random: u64,
    /// Guards what follows while threads line up for the next turn.
    mutex: std.atomic.Mutex = .unlocked,
    waiting: [max_streams + 1]bool = @splat(false),
    live: usize = 1,
    last: usize = 0,
    started: usize = 0,
    /// The thread whose turn it is. The caller of run is number max_streams.
    turn: std.atomic.Value(usize) = .init(nobody),
    write_error: ?anyerror = null,

    const caller = max_streams;
    const nobody = std.math.maxInt(usize);

    /// SplitMix64. Our own, so that a new Zig release keeps the recorded rounds.
    fn next(self: *Trace, below: u64) u64 {
        self.random +%= 0x9e3779b97f4a7c15;
        var z = self.random;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return (z ^ (z >> 31)) % below;
    }

    fn lock(self: *Trace) void {
        while (!self.mutex.tryLock()) std.Thread.yield() catch {};
    }

    /// Ends this thread's turn, if it has it, and waits for the next one.
    /// The first call of a thread comes while another one can have the turn, which
    /// does not matter: no turn is given before all threads wait.
    fn take(self: *Trace, id: usize) void {
        self.lock();
        self.turn.store(nobody, .release);
        self.waiting[id] = true;
        self.pick();
        self.mutex.unlock();
        while (self.turn.load(.acquire) != id) std.Thread.yield() catch {};
    }

    /// Ends this thread's last turn.
    fn leave(self: *Trace) void {
        self.lock();
        self.live -= 1;
        self.pick();
        self.mutex.unlock();
    }

    /// Gives the next turn once every thread waits for it.
    fn pick(self: *Trace) void {
        var n: usize = 0;
        for (self.waiting) |w| n += @intFromBool(w);
        if (n == 0 or n != self.live) return;
        var id = self.last;
        if (!self.waiting[id] or self.next(8) >= self.round.sticky) {
            var k = self.next(n);
            id = for (self.waiting, 0..) |w, i| {
                if (!w) continue;
                if (k == 0) break i;
                k -= 1;
            } else unreachable;
        }
        self.last = id;
        self.waiting[id] = false;
        self.turn.store(id, .release);
    }

    fn print(self: *Trace, comptime fmt: []const u8, args: anytype) void {
        self.out.print(fmt, args) catch |err| {
            self.write_error = err;
        };
    }

    fn counters(self: *Trace, group: *const collective.Group) void {
        self.print("\"ready\":{d},\"primed\":{d},\"done\":{d},\"failed\":{}}}}}\n", .{
            group.ready.load(.acquire), group.primed.load(.acquire), group.done.load(.acquire), group.failed.load(.acquire),
        });
    }
};

const Stream = struct {
    trace: *Trace,
    index: usize,
    iters: usize,
    start: u64 = 0,
    end: u64 = 0,
    sampled: bool = false,

    pub fn warm(_: *Stream) void {}
    pub fn fail(_: *Stream, _: anyerror) void {}

    // No start skew: the model has no time.
    pub fn now(self: *Stream) !u64 {
        return if (self.sampled) 100 else 1;
    }

    pub fn pair(self: *Stream, index: ?usize, progress: *collective.Progress) !void {
        if (index != null) self.sampled = true;
        const n = self.trace.round.write_fails;
        if (n != 0 and self.trace.next(n) == 0) return error.Write;
        progress.completed();
    }

    pub const Hooks = struct {
        pub fn spawn(config: std.Thread.SpawnConfig, comptime f: anytype, args: anytype) !std.Thread {
            const stream: *Stream = args[2];
            if (stream.trace.round.spawn_fails == stream.index) return error.SystemResources;
            stream.trace.live += 1;
            return std.Thread.spawn(config, f, args);
        }

        pub fn enter(stream: *Stream) void {
            stream.trace.take(stream.index);
        }

        pub fn wait(stream: *Stream) void {
            stream.trace.take(stream.index);
        }

        pub fn step(stream: *Stream, group: *const collective.Group, at: collective.At) void {
            const trace = stream.trace;
            trace.print("{{\"action\":{{\"stream\":{d},\"write\":{}}},\"state\":{{\"at\":\"{s}\",", .{ stream.index, at != .failing, @tagName(at) });
            trace.counters(group);
            if (at == .exited) trace.leave() else trace.take(stream.index);
        }

        pub fn spawned(streams: []Stream, group: *const collective.Group, ok: bool) void {
            const trace = streams[0].trace;
            trace.print("{{\"action\":{{\"spawn\":{}}},\"state\":{{", .{ok});
            trace.counters(group);
            trace.started += 1;
            if (!ok or trace.started == streams.len) trace.leave() else trace.take(Trace.caller);
        }
    };
};

/// Runs one round and writes it to `out`.
fn record(round: Round, seed: u64, out: *std.Io.Writer) !void {
    var trace: Trace = .{ .round = round, .out = out, .random = seed };
    var streams: [max_streams]Stream = undefined;
    for (&streams, 0..) |*s, i| s.* = .{ .trace = &trace, .index = i, .iters = round.iters };
    try out.print("{{\"model\":\"collective\",\"streams\":{d},\"iters\":{d}}}\n", .{ round.streams, round.iters });
    trace.take(Trace.caller);
    const result = collective.run(streams[0..round.streams]);
    if (trace.write_error) |err| return err;
    try out.print("{{\"end\":{{\"valid\":{}}}}}\n", .{if (result) |_| true else |_| false});
}

/// Runs `count` rounds of all kinds.
fn recordAll(seed: u64, count: u64, out: *std.Io.Writer) !void {
    var r: Trace = .{ .round = undefined, .out = undefined, .random = seed };
    for (0..count) |i| {
        const streams: usize = @intCast(2 + r.next(max_streams - 1));
        // One block, or two or three of sixteen WRITEs at least.
        const iters: usize = @intCast(if (i % 4 == 0) 32 + r.next(20) else 1 + r.next(6));
        try record(.{
            .streams = streams,
            .iters = iters,
            .spawn_fails = if (i % 8 == 7) @intCast(r.next(streams)) else null,
            .write_fails = if (i % 3 == 2) 5 * iters else 0,
            .sticky = if (i % 5 == 4) 6 else 0,
        }, r.next(std.math.maxInt(u64)), out);
    }
}

// The rounds in testdata/collective.ndjson. With this seed, they also differ if a
// stream took no new snapshot for its second block.
const committed_seed = 18;
const committed_rounds = 24;

/// collective-trace [<seed> <rounds>]: prints the rounds (make test-traces), by
/// default those in testdata/collective.ndjson (make update-traces).
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 1 and args.len != 3) return error.Usage;
    const seed = if (args.len == 1) committed_seed else try std.fmt.parseInt(u64, args[1], 10);
    const rounds = if (args.len == 1) committed_rounds else try std.fmt.parseInt(u64, args[2], 10);
    var out: std.Io.Writer.Allocating = .init(init.arena.allocator());
    try recordAll(seed, rounds, &out.writer);
    try std.Io.File.stdout().writeStreamingAll(init.io, out.written());
}

test "the rounds that the model accepts are the rounds of this code" {
    // `make update-traces` records them anew.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try recordAll(committed_seed, committed_rounds, &out.writer);
    // Rounds of every kind: a valid one, one without enough overlap or with a
    // WRITE that fails, and one without a thread.
    for ([_][]const u8{ "\"valid\":true", "\"at\":\"failing\"", "\"spawn\":false" }) |kind| {
        try std.testing.expect(std.mem.find(u8, out.written(), kind) != null);
    }
    try std.testing.expectEqualStrings(@embedFile("testdata/collective.ndjson"), out.written());
}
