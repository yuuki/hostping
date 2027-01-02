//! Records rounds of collective.zig for the formal model in
//! specs/Hostping/CollectiveRound, which replays them (make test-traces).
//!
//! The threads are real, but one runs at a time: before each access to what they share, a
//! thread waits for its turn, and after it a random number generator picks the next one. So a
//! seed always gives the same round, and every order of the accesses can occur. The streams
//! are fakes whose writes and clocks fail now and then. Each access that is a step of the
//! model becomes a line, with the value that was read or left there
//! (specs/Hostping/CollectiveRound/Trace.lean explains the lines).
//!
//! Two kinds of steps end in two accesses. The line then stands where the second could not
//! change it any more:
//! - A first write completes before its stream counts as primed. Nobody can look in between.
//! - A stream that goes on writing for the others read that not all are done, and then that
//!   no stream has failed. Its line stands at the first of the two.
const std = @import("std");
const collective = @import("collective.zig");

const Counter = std.atomic.Value(usize);
const Group = collective.GroupIn(Env);

const Saw = union(enum) {
    warm: struct { ready: usize },
    leaveReady: struct { count: usize, failed: bool },
    prime: struct { primed: usize },
    leavePrimed: struct { count: usize, failed: bool },
    note: struct { peer: usize },
    compare: struct { peer: usize, moved: bool },
    look: struct { failed: bool },
    write,
    finish: struct { done: usize },
    allDone: struct { done: usize },
    notYet: struct { done: usize },
    giveUp,
    keepUp,
    @"error",
    raise,
};

const Line = union(enum) {
    spawn: struct { ok: bool },
    stream: struct { id: usize, saw: Saw },
    ended: struct { valid: bool },
    /// A place that was kept for a step which then turned out to be another one.
    none,
};

/// What a stream's thread did last, as far as the next line depends on it.
const Thread = struct {
    primed: bool = false,
    done: bool = false,
    /// The last count that it read at a barrier or at the end.
    last: ?struct { of: enum { ready, primed, done }, count: usize, line: usize = 0 } = null,
    /// The stream whose progress is the next to be noted; all are, at the group's count.
    noted: usize = 0,
    before: [collective.max_streams]usize = undefined,
    /// The same for the comparison.
    compared: usize = 0,
};

const Recorder = struct {
    gpa: std.mem.Allocator,
    random: std.Random.SplitMix64,
    group: *Group,
    /// The caller is the thread after the last stream.
    turn: Counter,
    alive: [collective.max_streams + 1]bool = @splat(false),
    joining: bool = false,
    /// Out of 16: how often a thread goes on without a change.
    stay: u64,
    /// Out of 64: how often a thread cannot be started.
    spawn_fails: u64,
    threads: [collective.max_streams]Thread = @splat(.{}),
    lines: std.ArrayList(Line) = .empty,

    fn below(self: *Recorder, n: u64) u64 {
        return self.random.next() % n;
    }

    fn wait(self: *Recorder) void {
        while (self.turn.load(.acquire) != current) std.Thread.yield() catch {};
    }

    fn pass(self: *Recorder) void {
        if (self.alive[current] and self.below(16) < self.stay) return;
        var others: [collective.max_streams + 1]usize = undefined;
        var n: usize = 0;
        for (self.alive[0 .. self.group.count + 1], 0..) |alive, i| if (alive) {
            others[n] = i;
            n += 1;
        };
        if (n > 0) self.turn.store(others[self.below(n)], .release);
    }

    fn add(self: *Recorder, line: Line) usize {
        self.lines.append(self.gpa, line) catch @panic("out of memory");
        return self.lines.items.len - 1;
    }

    fn saw(self: *Recorder, what: Saw) void {
        _ = self.add(.{ .stream = .{ .id = current, .saw = what } });
    }

    fn isCaller(self: *const Recorder) bool {
        return current == self.group.count;
    }

    fn incremented(self: *Recorder, of: *const Env.Value(usize), to: usize) void {
        const thread = &self.threads[current];
        if (of == &self.group.ready) {
            self.saw(.{ .warm = .{ .ready = to } });
        } else if (of == &self.group.primed) {
            thread.primed = true;
            self.saw(.{ .prime = .{ .primed = to } });
        } else if (of == &self.group.done) {
            thread.done = true;
            self.saw(.{ .finish = .{ .done = to } });
        } else @panic("an unknown counter was incremented");
    }

    fn read(self: *Recorder, of: *const Env.Value(usize), count: usize) void {
        const thread = &self.threads[current];
        if (of == &self.group.ready) {
            thread.last = .{ .of = .ready, .count = count };
        } else if (of == &self.group.primed) {
            thread.last = .{ .of = .primed, .count = count };
        } else if (of == &self.group.done) {
            if (count == self.group.count) return self.saw(.{ .allDone = .{ .done = count } });
            thread.last = .{ .of = .done, .count = count, .line = self.add(.none) };
        } else if (thread.noted < self.group.count) {
            const peer = self.peerOf(of);
            thread.before[peer] = count;
            self.saw(.{ .note = .{ .peer = peer } });
            thread.noted += 1;
            thread.compared = 0;
        } else {
            const peer = self.peerOf(of);
            // No stream compares its own progress: that step of the model has no access.
            if (thread.compared == current and peer == current + 1) self.compared(current, true);
            self.compared(peer, count != thread.before[peer]);
            if (peer + 1 == current and current + 1 == self.group.count and count != thread.before[peer]) self.compared(current, true);
        }
    }

    fn compared(self: *Recorder, peer: usize, moved: bool) void {
        self.saw(.{ .compare = .{ .peer = peer, .moved = moved } });
        const thread = &self.threads[current];
        thread.compared = peer + 1;
        if (thread.compared == self.group.count) thread.noted = 0;
    }

    fn peerOf(self: *const Recorder, of: *const Env.Value(usize)) usize {
        for (self.group.progress[0..self.group.count], 0..) |*p, i| if (of == &p.count) return i;
        @panic("an unknown counter was read");
    }

    fn looked(self: *Recorder, failed: bool) void {
        const thread = &self.threads[current];
        const last = thread.last orelse return self.saw(.{ .look = .{ .failed = failed } });
        switch (last.of) {
            .ready, .primed => {
                if (!failed and last.count != self.group.count) return; // It goes on waiting.
                self.saw(if (last.of == .ready)
                    .{ .leaveReady = .{ .count = last.count, .failed = failed } }
                else
                    .{ .leavePrimed = .{ .count = last.count, .failed = failed } });
            },
            .done => if (failed) self.saw(.giveUp) else {
                self.lines.items[last.line] = .{ .stream = .{ .id = current, .saw = .{ .notYet = .{ .done = last.count } } } };
            },
        }
        thread.last = null;
    }

    fn wrote(self: *Recorder) void {
        const thread = &self.threads[current];
        if (thread.done) self.saw(.keepUp) else if (thread.primed) self.saw(.write);
    }
};

var recorder: Recorder = undefined;
threadlocal var current: usize = undefined;

/// What collective.zig has as `Threads`, with a turn for each access.
const Env = struct {
    pub fn Value(comptime T: type) type {
        return struct {
            raw: T,

            const Self = @This();

            pub fn init(value: T) Self {
                return .{ .raw = value };
            }

            pub fn load(self: *const Self, comptime order: std.builtin.AtomicOrder) T {
                // A stream reads its own progress to count on, which no other one can see.
                if (order == .monotonic) return self.raw;
                // After the threads have ended, the caller is alone.
                if (recorder.isCaller() and recorder.joining) return self.raw;
                recorder.wait();
                defer recorder.pass();
                if (T == bool) recorder.looked(self.raw) else recorder.read(self, self.raw);
                return self.raw;
            }

            pub fn store(self: *Self, value: T, comptime _: std.builtin.AtomicOrder) void {
                recorder.wait();
                defer recorder.pass();
                self.raw = value;
                if (T != bool) return recorder.wrote();
                if (recorder.isCaller()) _ = recorder.add(.{ .spawn = .{ .ok = false } }) else recorder.saw(.raise);
            }

            pub fn fetchAdd(self: *Self, n: T, comptime _: std.builtin.AtomicOrder) T {
                recorder.wait();
                defer recorder.pass();
                defer self.raw += n;
                recorder.incremented(self, self.raw + n);
                return self.raw;
            }
        };
    }

    pub const Thread = std.Thread;

    pub fn spawn(comptime function: anytype, args: anytype) !std.Thread {
        recorder.wait();
        defer recorder.pass();
        const id = args[1];
        if (recorder.below(64) < recorder.spawn_fails) return error.SystemResources;
        const thread = try std.Thread.spawn(.{}, entry, .{ id, function, args });
        recorder.alive[id] = true;
        _ = recorder.add(.{ .spawn = .{ .ok = true } });
        return thread;
    }

    fn entry(id: usize, comptime function: anytype, args: anytype) void {
        current = id;
        @call(.auto, function, args);
        recorder.wait();
        recorder.alive[id] = false;
        recorder.pass();
    }

    pub fn join(thread: std.Thread) void {
        if (!recorder.joining) {
            recorder.wait();
            recorder.joining = true;
            recorder.alive[current] = false;
            recorder.pass();
        }
        thread.join();
    }

    pub fn yield() void {}
};

const Fake = struct {
    iters: usize,
    random: std.Random.SplitMix64,
    /// Out of 256: how often a write or a reading of the clock fails.
    fails: u64,
    start: u64 = 0,
    end: u64 = 0,

    fn flaky(self: *Fake, of: u64) !void {
        if (self.random.next() % of < self.fails) return error.Fake;
    }

    pub fn warm(_: *Fake) void {}

    pub fn now(self: *Fake) !u64 {
        try self.flaky(256);
        return 0;
    }

    pub fn pair(self: *Fake, index: ?usize, progress: anytype) !void {
        // A write for the others alone is rare, so it fails more often.
        try self.flaky(if (index == null) 32 else 256);
        progress.completed();
    }

    pub fn fail(_: *Fake, err: anyerror) void {
        // The comparison has written this one down.
        if (err == error.InsufficientOverlap) return;
        recorder.wait();
        defer recorder.pass();
        recorder.saw(.@"error");
    }
};

/// What has to occur in the rounds: otherwise a pass could mean that nothing interesting
/// happened.
const Situation = enum {
    valid,
    too_little_overlap,
    spawn_failed,
    error_before_sampling,
    error_while_sampling,
    error_after_sampling,
    barrier_left_after_failure,
    sampling_stopped_after_failure,
    tail_left_after_failure,
    more_than_one_block,
    more_than_two_streams,
};
const Situations = std.EnumSet(Situation);

/// Runs the round of a seed and appends its lines to `out`.
fn record(gpa: std.mem.Allocator, out: *std.Io.Writer, seed: u64, reached: *Situations) !void {
    var random: std.Random.SplitMix64 = .init(seed);
    const count = 2 + random.next() % 3;
    // One short block, or two of 16 writes each.
    const iters = if (random.next() % 4 == 0) 32 else 1 + random.next() % 3;
    // Half the rounds can only fail for too little overlap.
    const fails: u64 = if (random.next() % 2 == 0) 0 else 8;
    const blocks = collective.blocksOf(iters);

    var group: Group = .{ .count = count };
    recorder = .{
        .gpa = gpa,
        .random = .init(random.next()),
        .group = &group,
        .turn = .init(count),
        .stay = ([_]u64{ 0, 0, 8, 15 })[random.next() % 4],
        .spawn_fails = if (random.next() % 8 == 0) 16 else 0,
    };
    recorder.alive[count] = true;
    defer recorder.lines.deinit(gpa);
    current = count;
    var fakes: [4]Fake = undefined;
    for (fakes[0..count]) |*f| f.* = .{ .iters = iters, .random = .init(random.next()), .fails = fails };
    const valid = if (group.run(fakes[0..count])) |_| true else |_| false;
    _ = recorder.add(.{ .ended = .{ .valid = valid } });

    if (valid) reached.insert(.valid);
    if (valid and blocks > 1) reached.insert(.more_than_one_block);
    if (valid and count > 2) reached.insert(.more_than_two_streams);
    try out.print("{{\"model\":\"collective_round\",\"seed\":{d},\"streams\":{d},\"blocks\":{d},\"writes\":{d}}}\n", .{ seed, count, blocks, iters / blocks });
    var primed: [4]bool = @splat(false);
    var done: [4]bool = @splat(false);
    for (recorder.lines.items) |line| {
        switch (line) {
            .none => continue,
            .spawn => |s| if (!s.ok) reached.insert(.spawn_failed),
            .ended => {},
            .stream => |s| switch (s.saw) {
                .leavePrimed => |l| {
                    primed[s.id] = true;
                    if (l.failed) reached.insert(.barrier_left_after_failure);
                },
                .finish => done[s.id] = true,
                .compare => |c| if (!c.moved) reached.insert(.too_little_overlap),
                .look => |l| if (l.failed) reached.insert(.sampling_stopped_after_failure),
                .giveUp => reached.insert(.tail_left_after_failure),
                .@"error" => reached.insert(if (done[s.id]) .error_after_sampling else if (primed[s.id]) .error_while_sampling else .error_before_sampling),
                else => {},
            },
        }
        try write(out, line);
        try out.writeByte('\n');
    }
}

/// A value without fields is its name, and one with fields is an object with that key: the
/// JSON of Lean.
fn write(out: *std.Io.Writer, value: anytype) !void {
    switch (@typeInfo(@TypeOf(value))) {
        .@"union" => switch (value) {
            inline else => |fields, tag| if (@TypeOf(fields) == void)
                try out.print("\"{s}\"", .{@tagName(tag)})
            else {
                try out.print("{{\"{s}\":{{", .{@tagName(tag)});
                inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names, 0..) |name, i| {
                    if (i > 0) try out.writeByte(',');
                    try out.print("\"{s}\":", .{name});
                    try write(out, @field(fields, name));
                }
                try out.writeAll("}}");
            },
        },
        .bool => try out.writeAll(if (value) "true" else "false"),
        else => try out.print("{d}", .{value}),
    }
}

/// The rounds in specs/traces/collective_round.ndjson.
const committed = [_]u64{ 0, 1, 2, 15, 19, 538, 811, 979 };

fn recordAll(gpa: std.mem.Allocator, out: *std.Io.Writer, seeds: []const u64) !void {
    var reached: Situations = .empty;
    for (seeds) |seed| try record(gpa, out, seed, &reached);
    for (std.enums.values(Situation)) |situation| if (!reached.contains(situation)) {
        std.debug.print("no round reached: {t}\n", .{situation});
        return error.MissingSituation;
    };
}

test "the committed rounds are what collective.zig does" {
    // After a change that is meant, run `make update-traces` and `make test-traces`.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try recordAll(std.testing.allocator, &out.writer, &committed);
    try std.testing.expectEqualStrings(@embedFile("collective_round.ndjson"), out.written());
}

/// round_trace prints the committed rounds; round_trace <n> <seed> prints n others.
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &file.interface;
    if (args.len == 1) {
        try recordAll(init.gpa, out, &committed);
    } else if (args.len == 3) {
        const seeds = try arena.alloc(u64, try std.fmt.parseInt(usize, args[1], 10));
        const first = try std.fmt.parseInt(u64, args[2], 10);
        for (seeds, 0..) |*seed, i| seed.* = first +% i;
        try recordAll(init.gpa, out, seeds);
    } else return error.Usage;
    try out.flush();
}
