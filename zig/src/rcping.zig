//! The RC mutual probe's burst (verbs_linux.zig mutualVerbsRc): which
//! completion belongs to which ping, when the burst ends and what a completion
//! error says. Kept free of ibverbs so `zig build test` covers it on any host.
//!
//! Both QPs of the pair belong to this process and each has one CQ for its
//! sends and receives. Nothing takes back the work requests of a ping that
//! timed out, so their completions can still arrive while a later ping waits.
//! Every work request therefore carries its ping's number and its direction in
//! wr_id, and a successful completion counts only for the ping it names.
const std = @import("std");

/// The two ends of the pair, named as the caller passed them.
pub const Side = enum {
    src,
    dst,

    fn peer(self: Side) Side {
        return if (self == .src) .dst else .src;
    }
};

pub const Op = enum(u1) { send = 0, recv = 1 };

/// wrId is the wr_id of ping `seq`'s send or receive. seq is unique within a
/// burst over both directions.
pub fn wrId(seq: u64, op: Op) u64 {
    return seq << 1 | @backingInt(op);
}

fn opOf(wr_id: u64) Op {
    return if (wr_id & 1 == 1) .recv else .send;
}

/// The fields of an ibv_wc that stay valid when it completed in error.
pub const Completion = struct {
    wr_id: u64,
    status: u32,
};

// ibv_wc_status values; verbs_linux.zig checks them against the header.
pub const wc_success: u32 = 0;
pub const wc_loc_len_err: u32 = 1;
pub const wc_loc_qp_op_err: u32 = 2;
pub const wc_loc_eec_op_err: u32 = 3;
pub const wc_loc_prot_err: u32 = 4;
pub const wc_wr_flush_err: u32 = 5;
pub const wc_mw_bind_err: u32 = 6;
pub const wc_loc_access_err: u32 = 8;

/// A work request that completed in error.
pub const Fault = struct {
    side: Side,
    op: Op,
    status: u32,

    /// Whether this end refused its own work request (a bad length, key or
    /// operation). That is a setup failure of the probe and says nothing about
    /// the path, unlike an exhausted retry or an error the peer returned.
    pub fn isLocal(self: Fault) bool {
        return switch (self.status) {
            wc_loc_len_err, wc_loc_qp_op_err, wc_loc_eec_op_err, wc_loc_prot_err, wc_mw_bind_err, wc_loc_access_err => true,
            else => false,
        };
    }

    /// How close the status is to the cause. One failure shows up several
    /// times: a receive refused on one end is a remote error on the other, and
    /// everything else posted to a failed QP is flushed.
    fn rank(self: Fault) u2 {
        if (self.isLocal()) return 2;
        return if (self.status == wc_wr_flush_err) 0 else 1;
    }
};

/// Why a burst ended before its last ping.
pub const Stop = union(enum) {
    /// A completion error. It left that QP in the error state, which no later
    /// ping can get out of.
    fault: Fault,
    /// A verbs or clock call failed (the io's own error) and neither CQ held a
    /// completion error that explains it.
    call: anyerror,

    /// Whether the burst ended on this host's own failure, which says nothing
    /// about the path.
    pub fn isLocal(self: Stop) bool {
        return switch (self) {
            .fault => |f| f.isLocal(),
            .call => true,
        };
    }
};

pub const Burst = struct {
    /// Round trips completed: rtts[0..recvd] is filled.
    recvd: u32,
    /// Round trips that were answered or timed out before the burst ended.
    ran: u32,
    stop: ?Stop,

    /// The round trips to report as sent, of n asked for. A failed path would
    /// have answered none of those left, so they count; after a local failure
    /// only the ones that were run were measured.
    pub fn sent(self: Burst, n: u32) u32 {
        const s = self.stop orelse return n;
        return if (s.isLocal()) self.ran else n;
    }
};

/// After the first completion error, how long both CQs are still read for a
/// completion closer to the cause.
pub const settle_ns: u64 = 1_000_000;

const Ping = union(enum) { rtt: u64, timeout, stop: Stop };

/// burst runs rtts.len round trips, src to dst and back, each direction given
/// timeout_ns. A ping that times out loses its round trip only: RC may still be
/// retransmitting, and the QP may recover. A completion error or a failed call
/// ends the burst (Burst.sent says how the round trips not run count).
///
/// io supplies the verbs:
///   now() !u64                          monotonic ns
///   post(from: Side, seq: u64) !u64     the receive on the peer of `from`,
///                                       then the send on `from`, with wrId
///                                       ids; returns now() just before the send
///   poll(side: Side) !?Completion       one completion of that side's CQ
pub fn burst(io: anytype, timeout_ns: u64, rtts: []u64) Burst {
    var recvd: u32 = 0;
    var seq: u64 = 0;
    for (0..rtts.len) |ran| {
        var sum: u64 = 0;
        const answered = for ([_]Side{ .src, .dst }) |from| {
            seq += 1;
            switch (ping(io, from, seq, timeout_ns)) {
                .rtt => |ns| sum += ns,
                .timeout => break false,
                .stop => |s| return .{ .recvd = recvd, .ran = @intCast(ran), .stop = s },
            }
        } else true;
        if (!answered) continue;
        rtts[recvd] = sum;
        recvd += 1;
    }
    return .{ .recvd = recvd, .ran = @intCast(rtts.len), .stop = null };
}

fn ping(io: anytype, from: Side, seq: u64, timeout_ns: u64) Ping {
    return tryPing(io, from, seq, timeout_ns) catch |err| {
        // Some providers refuse a post to a QP that is in the error state; the
        // completion that put it there is then the cause.
        if (settle(io, null)) |f| return .{ .stop = .{ .fault = f } };
        return .{ .stop = .{ .call = err } };
    };
}

fn tryPing(io: anytype, from: Side, seq: u64, timeout_ns: u64) !Ping {
    const to = from.peer();
    const t0 = try io.post(from, seq);
    var sent = false;
    var received = false;
    while (!sent or !received) {
        if (try io.now() - t0 >= timeout_ns) return .timeout;
        if (!sent) {
            if (try io.poll(from)) |wc| {
                if (wc.status != wc_success) return .{ .stop = .{ .fault = settle(io, faultOf(from, wc)).? } };
                sent = wc.wr_id == wrId(seq, .send);
            }
        }
        if (!received) {
            if (try io.poll(to)) |wc| {
                if (wc.status != wc_success) return .{ .stop = .{ .fault = settle(io, faultOf(to, wc)).? } };
                received = wc.wr_id == wrId(seq, .recv);
            }
        }
    }
    return .{ .rtt = try io.now() - t0 };
}

fn faultOf(side: Side, wc: Completion) Fault {
    return .{ .side = side, .op = opOf(wc.wr_id), .status = wc.status };
}

/// settle reads both CQs for settle_ns after `first` and returns the error
/// closest to the cause, the earliest among equals; null when there is none.
/// Which end's CQ was read first must not decide whether a refused receive
/// reads as a path failure.
fn settle(io: anytype, first: ?Fault) ?Fault {
    var best = first;
    const t0 = io.now() catch return best;
    while (best == null or !best.?.isLocal()) {
        for ([_]Side{ .src, .dst }) |side| {
            const wc = (io.poll(side) catch return best) orelse continue;
            if (wc.status == wc_success) continue;
            const f = faultOf(side, wc);
            if (best == null or f.rank() > best.?.rank()) best = f;
        }
        const now = io.now() catch return best;
        if (now - t0 >= settle_ns) break;
    }
    return best;
}

/// A scripted pair of CQs. Each ping's two completions arrive `delay` after
/// its post unless the script says otherwise; time moves only when it is read.
const FakeIo = struct {
    const Event = struct { at: u64, side: Side, wc: Completion };
    const Rule = struct {
        seq: u64,
        /// Delay of the send and receive completions; null: never.
        send: ?u64 = 1_000,
        recv: ?u64 = 1_000,
        send_status: u32 = wc_success,
        recv_status: u32 = wc_success,
    };

    clock: u64 = 0,
    rules: []const Rule = &.{},
    fail_post_at: u64 = 0,
    events: [256]?Event = @splat(null),
    posts: u64 = 0,

    fn now(self: *FakeIo) !u64 {
        self.clock += 100;
        return self.clock;
    }

    fn post(self: *FakeIo, from: Side, seq: u64) !u64 {
        self.posts += 1;
        if (seq == self.fail_post_at) return error.Post;
        var r: Rule = .{ .seq = seq };
        for (self.rules) |x| {
            if (x.seq == seq) r = x;
        }
        if (r.send) |d| self.add(d, from, .{ .wr_id = wrId(seq, .send), .status = r.send_status });
        if (r.recv) |d| self.add(d, from.peer(), .{ .wr_id = wrId(seq, .recv), .status = r.recv_status });
        return self.clock;
    }

    fn add(self: *FakeIo, delay: u64, side: Side, wc: Completion) void {
        for (&self.events) |*e| {
            if (e.* == null) {
                e.* = .{ .at = self.clock + delay, .side = side, .wc = wc };
                return;
            }
        }
        unreachable;
    }

    /// The side's oldest completion that has arrived.
    fn poll(self: *FakeIo, side: Side) !?Completion {
        var oldest: ?*?Event = null;
        for (&self.events) |*e| {
            const ev = e.* orelse continue;
            if (ev.side != side or ev.at > self.clock) continue;
            if (oldest == null or ev.at < oldest.?.*.?.at) oldest = e;
        }
        const hit = oldest orelse return null;
        defer hit.* = null;
        return hit.*.?.wc;
    }
};

const test_timeout: u64 = 100_000;

test "a healthy burst times every round trip" {
    var io: FakeIo = .{};
    var rtts: [64]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(@as(u32, 64), b.recvd);
    try std.testing.expect(b.stop == null);
    try std.testing.expectEqual(@as(u64, 128), io.posts);
    for (rtts) |r| try std.testing.expect(r >= 2_000 and r < 4_000);
}

test "a completion after its ping timed out is not counted for a later ping" {
    // Ping 1 (src to dst) completes 50 us after its deadline, while ping 2
    // waits. Ping 2's own completions take 80 us: an RTT below that would be
    // ping 1's.
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 1, .send = test_timeout + 50_000, .recv = test_timeout + 50_000 },
        .{ .seq = 2, .send = 80_000, .recv = 80_000 },
    } };
    var rtts: [3]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(@as(u32, 2), b.recvd);
    try std.testing.expect(b.stop == null);
    try std.testing.expect(rtts[0] >= 81_000);
    try std.testing.expect(rtts[1] >= 2_000 and rtts[1] < 4_000);
}

test "a late receive is not taken for the send of the way back" {
    // Ping 2 (dst to src) is late on src's CQ only; ping 3 sends from src and
    // must wait for its own send completion there.
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 2, .recv = test_timeout + 10_000 },
        .{ .seq = 3, .send = 60_000 },
    } };
    var rtts: [2]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(@as(u32, 1), b.recvd);
    try std.testing.expect(rtts[0] >= 61_000);
}

test "a late receive is not taken for a later ping's receive" {
    // Only the receive is late, so a slow send cannot hide the mismatch.
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 1, .recv = test_timeout + 10_000 },
        .{ .seq = 2, .recv = 80_000 },
    } };
    var rtts: [2]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(@as(u32, 1), b.recvd);
    try std.testing.expect(rtts[0] >= 81_000);
}

test "a timeout alone does not end the burst" {
    var io: FakeIo = .{ .rules = &.{.{ .seq = 3, .send = null, .recv = null }} };
    var rtts: [4]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(@as(u32, 3), b.recvd);
    try std.testing.expect(b.stop == null);
}

test "a completion error ends the burst without waiting for the timeout" {
    var io: FakeIo = .{ .rules = &.{.{ .seq = 5, .send_status = 12, .recv = null }} };
    var rtts: [64]u64 = undefined;
    const b = burst(&io, 500_000_000, &rtts);
    try std.testing.expectEqual(@as(u32, 2), b.recvd);
    try std.testing.expectEqual(Fault{ .side = .src, .op = .send, .status = 12 }, b.stop.?.fault);
    // The path failed: the round trips not run count as unanswered.
    try std.testing.expect(!b.stop.?.isLocal());
    try std.testing.expectEqual(@as(u32, 64), b.sent(64));
    try std.testing.expectEqual(@as(u64, 5), io.posts);
    try std.testing.expect(io.clock < 2 * settle_ns);
}

test "the error of a timed-out ping ends the burst during a later one" {
    // The default case of a dead path: the retries run out after the ping's
    // deadline, and the next ping's send is flushed.
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 1, .send = test_timeout + 7_000, .send_status = 12, .recv = null },
        .{ .seq = 2, .send = 8_000, .send_status = wc_wr_flush_err, .recv = null },
    } };
    var rtts: [64]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(@as(u32, 0), b.recvd);
    try std.testing.expectEqual(Fault{ .side = .src, .op = .send, .status = 12 }, b.stop.?.fault);
    try std.testing.expectEqual(@as(u64, 2), io.posts);
}

test "a refused receive is the cause, not the remote error the sender saw" {
    // The sender's CQ is read first and its error arrives first.
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 1, .send = 1_000, .send_status = 11, .recv = 20_000, .recv_status = wc_loc_prot_err },
    } };
    var rtts: [4]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(Fault{ .side = .dst, .op = .recv, .status = wc_loc_prot_err }, b.stop.?.fault);
    try std.testing.expect(b.stop.?.fault.isLocal());
}

test "a receive error read first still yields to a later local one" {
    // dst's receive is flushed before src's send reports why.
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 1, .send = 20_000, .send_status = wc_loc_prot_err, .recv = 1_000, .recv_status = wc_wr_flush_err },
    } };
    var rtts: [4]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(Fault{ .side = .src, .op = .send, .status = wc_loc_prot_err }, b.stop.?.fault);
}

test "a flush gives way to the path error behind it" {
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 1, .send = 20_000, .send_status = 12, .recv = 1_000, .recv_status = wc_wr_flush_err },
    } };
    var rtts: [4]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(Fault{ .side = .src, .op = .send, .status = 12 }, b.stop.?.fault);
}

test "a local error counts only the round trips that were run" {
    // Round trip 2 times out; round trip 4 meets the error.
    var io: FakeIo = .{ .rules = &.{
        .{ .seq = 3, .send = null, .recv = null },
        .{ .seq = 6, .send_status = wc_loc_prot_err, .recv = null },
    } };
    var rtts: [64]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expect(b.stop.?.isLocal());
    try std.testing.expectEqual(@as(u32, 2), b.recvd);
    try std.testing.expectEqual(@as(u32, 3), b.sent(64));
}

test "a post refused because the QP failed reports what failed it" {
    var io: FakeIo = .{ .fail_post_at = 2, .rules = &.{
        .{ .seq = 1, .send = test_timeout + 7_000, .send_status = 12, .recv = null },
    } };
    var rtts: [4]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(Fault{ .side = .src, .op = .send, .status = 12 }, b.stop.?.fault);
    try std.testing.expectEqual(@as(u32, 4), b.sent(4));
}

test "a failed call ends the burst and keeps the round trips before it" {
    var io: FakeIo = .{ .fail_post_at = 7 };
    var rtts: [64]u64 = undefined;
    const b = burst(&io, test_timeout, &rtts);
    try std.testing.expectEqual(@as(u32, 3), b.recvd);
    try std.testing.expectEqual(error.Post, b.stop.?.call);
    try std.testing.expect(b.stop.?.isLocal());
    try std.testing.expectEqual(@as(u32, 3), b.sent(64));
}

test "only errors an end raises about its own work request are local" {
    const local = [_]u32{ 1, 2, 3, 4, 6, 8 };
    for (local) |s| try std.testing.expect((Fault{ .side = .src, .op = .send, .status = s }).isLocal());
    // Flushed, bad response, remote invalid request, access and operation
    // errors, retry and RNR retry exceeded, response timeout, general error.
    const path = [_]u32{ 5, 7, 9, 10, 11, 12, 13, 20, 21 };
    for (path) |s| try std.testing.expect(!(Fault{ .side = .src, .op = .send, .status = s }).isLocal());
}
