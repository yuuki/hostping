//! How a probe addresses an RNIC port, decided from what ibv_query_port and
//! the GID table report. Kept free of ibverbs so `zig build test` covers it on
//! any host; verbs_linux.zig fills `Port` from the verbs and acts on `Plan`.
//!
//! A RoCE port is addressed by a RoCEv2 GID (never the fe80 RoCEv1 GID 0) and
//! that path is unchanged. A port whose link layer is InfiniBand has no RoCEv2
//! GID: it is addressed by its LID, with no GRH (`is_global = 0`).
const std = @import("std");
const detail = @import("detail.zig");

pub const LinkLayer = enum {
    /// IBV_LINK_LAYER_UNSPECIFIED: what older providers report for an
    /// InfiniBand port, so it is read as InfiniBand.
    unspecified,
    infiniband,
    ethernet,

    pub fn isInfiniBand(self: LinkLayer) bool {
        return self != .ethernet;
    }
};

/// What a probe needs to know about one physical port.
pub const Port = struct {
    num: u8,
    link_layer: LinkLayer,
    active: bool,
    /// The port's base LID; 0 when the subnet manager has not assigned one.
    lid: u16,
    /// Non-zero RoCEv2 GIDs in the port's GID table.
    rocev2_gids: u16,
};

/// How a probe addressed its port. The numeric values are
/// HOSTPING_ADDR_* in include/hostping.h.
pub const Mode = enum(i32) {
    /// No live probe ran (the simulator).
    none = 0,
    /// A RoCEv2 GID with a GRH (`is_global = 1`).
    rocev2_gid = 1,
    /// An InfiniBand LID, no GRH (`is_global = 0`).
    ib_lid = 2,
    /// An InfiniBand LID with a GRH over GID index 0, tried only when the
    /// LID-only RTR is refused (a subnet that requires a GRH).
    ib_lid_grh = 3,
};

/// A read of the port scan that failed: which call, on which port (and GID
/// index), and the error number it gave (0 when it gave none).
pub const FailedRead = struct {
    call: Call,
    port: u8,
    index: u8 = 0,
    errno: i32,

    pub const Call = enum { ibv_query_port, ibv_query_gid, ibv_query_gid_ex };

    /// store writes the reason, "errno=5; ibv_query_gid port 1 index 3".
    pub fn store(self: FailedRead, d: *detail.Detail) void {
        d.clear();
        if (self.errno != 0) d.setErrno(self.errno);
        switch (self.call) {
            .ibv_query_port => d.append("{t} port {d}", .{ self.call, self.port }),
            .ibv_query_gid, .ibv_query_gid_ex => d.append("{t} port {d} index {d}", .{ self.call, self.port, self.index }),
        }
    }
};

/// The Linux errno values emptyGid looks at; verbs_linux.zig checks them
/// against <errno.h> at compile time.
pub const e_again: i32 = 11;
pub const e_inval: i32 = 22;
pub const e_nodata: i32 = 61;

/// emptyGid reports whether a failed read of a GID table entry, or of its
/// type, means that the entry is empty, which is a normal reading. The number
/// for an empty entry depends on the kernel:
///   - 5.10 and later: ENODATA from the uverbs ioctl, EINVAL from sysfs.
///   - 4.17 to 5.9: sysfs only; a zero GID, and EINVAL from gid_attrs/types.
///   - 4.4 to 4.16: EAGAIN from sysfs, for the GID too.
/// libibverbs turns ENODATA and a zero GID into a successful ibv_query_gid,
/// but passes the others on. EINVAL and EAGAIN can have another cause; they
/// are read as empty, so that a healthy RoCE port never reports a failed read.
pub fn emptyGid(errno: i32) bool {
    return switch (errno) {
        e_again, e_inval, e_nodata => true,
        else => false,
    };
}

/// What a read of a GID entry's type says. `other` includes an entry that is
/// empty by now.
pub const GidType = enum { rocev2, other, unread };

/// sysfsGidType reads the content of gid_attrs/types/<index>, or the error
/// number of the failed read.
pub fn sysfsGidType(read: union(enum) { text: []const u8, errno: i32 }) GidType {
    switch (read) {
        .text => |s| {
            if (s.len == 0) return .unread;
            return if (std.ascii.findIgnoreCase(s, "roce v2") != null) .rocev2 else .other;
        },
        .errno => |n| return if (emptyGid(n)) .other else .unread,
    }
}

/// Why a port cannot be probed at all.
pub const Skip = union(enum) {
    /// No active port with a RoCEv2 GID and no InfiniBand port: the RoCE
    /// failure the probe always had (error.Gid).
    no_rocev2_gid,
    /// An InfiniBand port exists but none is ACTIVE (error.PortDown).
    ib_port_not_active,
    /// An InfiniBand port is ACTIVE but has LID 0: no subnet manager has
    /// configured it (error.NoLid).
    ib_no_lid,
    /// No usable address was found, but this read failed and could have
    /// hidden one (error.QueryPort, error.QueryGid).
    unread: FailedRead,
};

pub const Plan = union(enum) {
    /// Address the device by RoCEv2 GIDs over every active port, exactly as
    /// before InfiniBand ports were supported.
    rocev2,
    /// Address the device by this InfiniBand port's LID.
    ib: struct { port: u8, lid: u16 },
    skip: Skip,
};

/// Unicast LIDs are 0x0001..0xbfff; 0 is unassigned and 0xc000.. multicast.
fn unicastLid(lid: u16) bool {
    return lid != 0 and lid < 0xc000;
}

/// noAddress is why a device has no usable address: `cause`, unless a read
/// failed. Then the ports that were read are no proof of `cause`.
pub fn noAddress(failed: ?FailedRead, cause: Skip) Skip {
    return if (failed) |f| .{ .unread = f } else cause;
}

/// plan picks how to address a device from its ports, in port order. RoCE
/// wins whenever any active non-InfiniBand port has a RoCEv2 GID, so a RoCE
/// device is probed exactly as before. Otherwise the first ACTIVE InfiniBand
/// port with a unicast LID is used. When none is usable the skip names the
/// InfiniBand cause if there is an InfiniBand port at all. `ports` are the
/// ports that could be read and `failed` is the first read that failed; it
/// matters only when no port is usable (noAddress).
pub fn plan(ports: []const Port, failed: ?FailedRead) Plan {
    for (ports) |p| {
        if (p.active and !p.link_layer.isInfiniBand() and p.rocev2_gids > 0) return .rocev2;
    }
    for (ports) |p| {
        if (p.active and p.link_layer.isInfiniBand() and unicastLid(p.lid)) {
            return .{ .ib = .{ .port = p.num, .lid = p.lid } };
        }
    }
    var cause: Skip = .no_rocev2_gid;
    for (ports) |p| {
        if (!p.link_layer.isInfiniBand()) continue;
        if (p.active) {
            cause = .ib_no_lid;
            break;
        }
        cause = .ib_port_not_active;
    }
    return .{ .skip = noAddress(failed, cause) };
}

/// skipError is the probe error for a skip; errclass.verbsRC gives each cause
/// its own HOSTPING_ERR_* code, and a failed read HOSTPING_ERR_DEVICE_QUERY.
pub fn skipError(s: Skip) anyerror {
    return switch (s) {
        .no_rocev2_gid => error.Gid,
        .ib_port_not_active => error.PortDown,
        .ib_no_lid => error.NoLid,
        .unread => |f| switch (f.call) {
            .ibv_query_port => error.QueryPort,
            .ibv_query_gid, .ibv_query_gid_ex => error.QueryGid,
        },
    };
}

/// ibv_wc_status values the GRH retry looks at; verbs_linux.zig checks them
/// against <infiniband/verbs.h> at compile time.
pub const wc_bad_resp_err: u32 = 7;
pub const wc_rem_inv_req_err: u32 = 9;
pub const wc_rem_access_err: u32 = 10;
pub const wc_rem_op_err: u32 = 11;
pub const wc_retry_exc_err: u32 = 12;
pub const wc_rnr_retry_exc_err: u32 = 13;
pub const wc_resp_timeout_err: u32 = 20;

/// retryOtherMode reports whether a loopback WRITE that completed with
/// `status` on an InfiniBand port is worth one more try with the other
/// addressing mode (LID alone, or LID plus a GRH over GID index 0). Only the
/// errors that say the request left the port and no good answer came back
/// qualify: the retry counter ran out, or the responder refused or answered
/// badly. Local errors (a bad MR, a flushed WR) would fail the same way again.
pub fn retryOtherMode(status: u32) bool {
    return switch (status) {
        wc_bad_resp_err,
        wc_rem_inv_req_err,
        wc_rem_access_err,
        wc_rem_op_err,
        wc_retry_exc_err,
        wc_rnr_retry_exc_err,
        wc_resp_timeout_err,
        => true,
        else => false,
    };
}

/// portFault reports whether a loopback that failed on an InfiniBand port
/// failed at the port itself: its last WRITE, in the last addressing mode
/// the probe tried, completed with one of the errors retryOtherMode retries
/// on. The loopback only gives up on such an error once the other mode has
/// been tried too (or could not connect, or does not exist), so it means no
/// mode made the port answer its own WRITE. Every other probe of the same
/// port would wait out the same retry budget, which is what lets the caller
/// stop probing the port for the rest of its run. RoCE ports never qualify.
pub fn portFault(ib: bool, wc_failed: bool, status: u32) bool {
    return ib and wc_failed and retryOtherMode(status);
}

/// ibOrder is the order an InfiniBand loopback tries its addressing modes:
/// the mode that last worked on the port first, LID alone otherwise.
pub fn ibOrder(cached: ?Mode) [2]Mode {
    if (cached) |m| {
        if (m == .ib_lid_grh) return .{ .ib_lid_grh, .ib_lid };
    }
    return .{ .ib_lid, .ib_lid_grh };
}

/// ModeCache remembers, per device and port, the InfiniBand addressing mode
/// whose loopback last completed, so later probes start with it instead of
/// paying for a failed attempt every time. It holds a fixed number of ports;
/// past that the oldest entry is replaced. Not thread-safe: the caller locks.
pub const ModeCache = struct {
    pub const capacity = 64;
    const name_len = 64;

    const Entry = struct {
        name: [name_len]u8,
        len: u8,
        port: u8,
        mode: Mode,
    };

    entries: [capacity]Entry = undefined,
    n: usize = 0,
    next: usize = 0,

    fn find(self: *const ModeCache, name: []const u8, port: u8) ?usize {
        if (name.len > name_len) return null;
        for (self.entries[0..self.n], 0..) |e, i| {
            if (e.port == port and std.mem.eql(u8, e.name[0..e.len], name)) return i;
        }
        return null;
    }

    pub fn get(self: *const ModeCache, name: []const u8, port: u8) ?Mode {
        const i = self.find(name, port) orelse return null;
        return self.entries[i].mode;
    }

    pub fn put(self: *ModeCache, name: []const u8, port: u8, mode: Mode) void {
        if (name.len > name_len) return;
        if (self.find(name, port)) |i| {
            self.entries[i].mode = mode;
            return;
        }
        var i = self.n;
        if (self.n < capacity) {
            self.n += 1;
        } else {
            i = self.next;
            self.next = (self.next + 1) % capacity;
        }
        self.entries[i] = .{ .name = undefined, .len = @intCast(name.len), .port = port, .mode = mode };
        @memcpy(self.entries[i].name[0..name.len], name);
    }
};

const t = std.testing;

fn mkPort(num: u8, ll: LinkLayer, active: bool, lid: u16, gids: u16) Port {
    return .{ .num = num, .link_layer = ll, .active = active, .lid = lid, .rocev2_gids = gids };
}

test "a RoCE port with a RoCEv2 GID keeps GID addressing" {
    try t.expectEqual(Plan.rocev2, plan(&.{mkPort(1, .ethernet, true, 0, 2)}, null));
}

test "a RoCE port without a RoCEv2 GID is the old no-GID skip" {
    try t.expectEqual(Plan{ .skip = .no_rocev2_gid }, plan(&.{mkPort(1, .ethernet, true, 0, 0)}, null));
    try t.expectEqual(Plan{ .skip = .no_rocev2_gid }, plan(&.{mkPort(1, .ethernet, false, 0, 2)}, null));
    try t.expectEqual(Plan{ .skip = .no_rocev2_gid }, plan(&.{}, null));
}

test "an active InfiniBand port with a LID is addressed by LID" {
    try t.expectEqual(Plan{ .ib = .{ .port = 1, .lid = 7 } }, plan(&.{mkPort(1, .infiniband, true, 7, 0)}, null));
    // Older providers report the link layer of an IB port as unspecified.
    try t.expectEqual(Plan{ .ib = .{ .port = 1, .lid = 7 } }, plan(&.{mkPort(1, .unspecified, true, 7, 0)}, null));
}

test "InfiniBand skips name their cause" {
    try t.expectEqual(Plan{ .skip = .ib_no_lid }, plan(&.{mkPort(1, .infiniband, true, 0, 0)}, null));
    try t.expectEqual(Plan{ .skip = .ib_port_not_active }, plan(&.{mkPort(1, .infiniband, false, 7, 0)}, null));
    // A multicast LID is no port address.
    try t.expectEqual(Plan{ .skip = .ib_no_lid }, plan(&.{mkPort(1, .infiniband, true, 0xc001, 0)}, null));
    try t.expectEqual(error.NoLid, skipError(.ib_no_lid));
    try t.expectEqual(error.PortDown, skipError(.ib_port_not_active));
    try t.expectEqual(error.Gid, skipError(.no_rocev2_gid));
}

test "the first usable InfiniBand port wins" {
    const ports = [_]Port{ mkPort(1, .infiniband, false, 3, 0), mkPort(2, .infiniband, true, 9, 0) };
    try t.expectEqual(Plan{ .ib = .{ .port = 2, .lid = 9 } }, plan(&ports, null));
}

test "RoCE wins over InfiniBand on a mixed device" {
    const ports = [_]Port{ mkPort(1, .infiniband, true, 3, 0), mkPort(2, .ethernet, true, 0, 1) };
    try t.expectEqual(Plan.rocev2, plan(&ports, null));
}

const port_failed: FailedRead = .{ .call = .ibv_query_port, .port = 2, .errno = 5 };
const gid_failed: FailedRead = .{ .call = .ibv_query_gid, .port = 1, .index = 3, .errno = 5 };

test "a failed read is the skip when no port is usable" {
    // No port could be read at all.
    try t.expectEqual(Plan{ .skip = .{ .unread = port_failed } }, plan(&.{}, port_failed));
    // An active RoCE port whose GIDs could not all be read.
    try t.expectEqual(Plan{ .skip = .{ .unread = gid_failed } }, plan(&.{mkPort(1, .ethernet, true, 0, 0)}, gid_failed));
    // The other port may have been the usable one.
    try t.expectEqual(Plan{ .skip = .{ .unread = port_failed } }, plan(&.{mkPort(1, .ethernet, false, 0, 0)}, port_failed));
    try t.expectEqual(Plan{ .skip = .{ .unread = port_failed } }, plan(&.{mkPort(1, .infiniband, false, 7, 0)}, port_failed));
    try t.expectEqual(Plan{ .skip = .{ .unread = port_failed } }, plan(&.{mkPort(1, .infiniband, true, 0, 0)}, port_failed));
}

test "a usable port is probed although another read failed" {
    try t.expectEqual(Plan.rocev2, plan(&.{mkPort(1, .ethernet, true, 0, 1)}, port_failed));
    try t.expectEqual(Plan.rocev2, plan(&.{mkPort(1, .ethernet, true, 0, 1)}, gid_failed));
    try t.expectEqual(Plan{ .ib = .{ .port = 1, .lid = 7 } }, plan(&.{mkPort(1, .infiniband, true, 7, 0)}, port_failed));
}

test "a failed read is a setup error that names the call" {
    const errclass = @import("errclass.zig");
    const abi = @import("abi.zig");
    var type_failed = gid_failed;
    type_failed.call = .ibv_query_gid_ex;
    var no_errno = port_failed;
    no_errno.errno = 0;
    const cases = [_]struct { f: FailedRead, err: anyerror, text: []const u8 }{
        .{ .f = port_failed, .err = error.QueryPort, .text = "errno=5; ibv_query_port port 2" },
        .{ .f = no_errno, .err = error.QueryPort, .text = "ibv_query_port port 2" },
        .{ .f = gid_failed, .err = error.QueryGid, .text = "errno=5; ibv_query_gid port 1 index 3" },
        .{ .f = type_failed, .err = error.QueryGid, .text = "errno=5; ibv_query_gid_ex port 1 index 3" },
    };
    for (cases) |c| {
        const err = skipError(noAddress(c.f, .no_rocev2_gid));
        try t.expectEqual(c.err, err);
        try t.expectEqual(abi.ERR_DEVICE_QUERY, errclass.verbsRC(err));
        try t.expect(!errclass.isConnectivity(err));
        var d: detail.Detail = .{};
        d.set("{s}", .{"stale"});
        c.f.store(&d);
        try t.expectEqualStrings(c.text, d.get());
    }
    try t.expectEqual(error.Gid, skipError(noAddress(null, .no_rocev2_gid)));
}

test "an empty GID entry is not a failed read" {
    for ([_]i32{ e_again, e_inval, e_nodata }) |n| {
        try t.expect(emptyGid(n));
        try t.expectEqual(GidType.other, sysfsGidType(.{ .errno = n }));
    }
    // No number, EPERM, ENOENT, EIO, EACCES, ENODEV.
    for ([_]i32{ 0, 1, 2, 5, 13, 19 }) |n| {
        try t.expect(!emptyGid(n));
        try t.expectEqual(GidType.unread, sysfsGidType(.{ .errno = n }));
    }
}

test "the sysfs GID type is read from its text" {
    try t.expectEqual(GidType.rocev2, sysfsGidType(.{ .text = "RoCE v2\n" }));
    try t.expectEqual(GidType.other, sysfsGidType(.{ .text = "IB/RoCE v1\n" }));
    try t.expectEqual(GidType.unread, sysfsGidType(.{ .text = "" }));
}

test "a remote completion error retries with the other mode, a local one does not" {
    try t.expect(retryOtherMode(wc_retry_exc_err));
    try t.expect(retryOtherMode(wc_rem_access_err));
    try t.expect(retryOtherMode(wc_resp_timeout_err));
    try t.expect(!retryOtherMode(0)); // success
    try t.expect(!retryOtherMode(4)); // local protection error
    try t.expect(!retryOtherMode(5)); // flushed
}

test "only a port-level completion error on InfiniBand is a port fault" {
    try t.expect(portFault(true, true, wc_retry_exc_err));
    try t.expect(portFault(true, true, wc_resp_timeout_err));
    try t.expect(!portFault(false, true, wc_retry_exc_err)); // RoCE
    try t.expect(!portFault(true, false, wc_retry_exc_err)); // not a completion error
    try t.expect(!portFault(true, true, 4)); // local protection error
    try t.expect(!portFault(true, true, 5)); // flushed
}

test "the cached mode is tried first" {
    try t.expectEqual([2]Mode{ .ib_lid, .ib_lid_grh }, ibOrder(null));
    try t.expectEqual([2]Mode{ .ib_lid, .ib_lid_grh }, ibOrder(.ib_lid));
    try t.expectEqual([2]Mode{ .ib_lid_grh, .ib_lid }, ibOrder(.ib_lid_grh));
}

test "mode cache is per device and port" {
    var mc: ModeCache = .{};
    try t.expectEqual(@as(?Mode, null), mc.get("dev0", 1));
    mc.put("dev0", 1, .ib_lid_grh);
    mc.put("dev1", 1, .ib_lid);
    try t.expectEqual(@as(?Mode, .ib_lid_grh), mc.get("dev0", 1));
    try t.expectEqual(@as(?Mode, .ib_lid), mc.get("dev1", 1));
    try t.expectEqual(@as(?Mode, null), mc.get("dev0", 2));
    mc.put("dev0", 1, .ib_lid);
    try t.expectEqual(@as(?Mode, .ib_lid), mc.get("dev0", 1));
    try t.expectEqual(@as(usize, 2), mc.n);
}

test "a full mode cache replaces its oldest entry" {
    var mc: ModeCache = .{};
    var buf: [8]u8 = undefined;
    var i: usize = 0;
    while (i < ModeCache.capacity + 1) : (i += 1) {
        const name = std.fmt.bufPrint(&buf, "d{d}", .{i}) catch unreachable;
        mc.put(name, 1, .ib_lid_grh);
    }
    try t.expectEqual(@as(usize, ModeCache.capacity), mc.n);
    try t.expectEqual(@as(?Mode, null), mc.get("d0", 1));
    try t.expectEqual(@as(?Mode, .ib_lid_grh), mc.get("d64", 1));
}
