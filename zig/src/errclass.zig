const std = @import("std");
const abi = @import("abi.zig");

/// Connectivity-class errors mean the RoCE path between the two endpoints did
/// not come up, or came up but carried no completion. Everything else (missing
/// device, no usable GID or LID, PD/CQ/QP/MR allocation, bad arguments) is a local
/// setup failure that says nothing about the path, so hostping_mutual must not
/// report it as a measured "not connected" result.
pub fn isConnectivity(err: anyerror) bool {
    return switch (err) {
        error.Connect, error.Rtr, error.Rts, error.Timeout, error.Wc, error.Post, error.Poll => true,
        else => false,
    };
}

/// verbsRC maps a probe error to the HOSTPING_ERR_* code in include/hostping.h
/// (abi.ERR_*), which is all a caller classifies a failure by. The
/// connectivity-class errors map to ERR_TIMEOUT, ERR_NO_ROUTE or ERR_CONNECT;
/// nothing else does. A setup error without a code of its own is ERR_VERBS.
pub fn verbsRC(err: anyerror) i32 {
    return switch (err) {
        error.NoDevice => abi.ERR_NO_DEVICE,
        error.Timeout => abi.ERR_TIMEOUT,
        error.NoGDR => abi.ERR_NO_GDR,
        error.Gid => abi.ERR_PORT,
        error.NoLid => abi.ERR_NO_LID,
        error.PortDown => abi.ERR_PORT_NOT_ACTIVE,
        error.Port => abi.ERR_PORT_UNUSABLE,
        // A read failed, so no port or GID is known to be missing.
        error.Device, error.QueryPort, error.QueryGid => abi.ERR_DEVICE_QUERY,
        error.Connect => abi.ERR_NO_ROUTE,
        else => if (isConnectivity(err)) abi.ERR_CONNECT else abi.ERR_VERBS,
    };
}

test "connectivity class is the handshake, completion and timeout failures" {
    const conn = [_]anyerror{ error.Connect, error.Rtr, error.Rts, error.Timeout, error.Wc, error.Post, error.Poll };
    for (conn) |e| {
        try std.testing.expect(isConnectivity(e));
        const rc = verbsRC(e);
        try std.testing.expect(rc == 4 or rc == 5 or rc == 12);
    }
}

test "setup failures are not connectivity class" {
    const setup = [_]anyerror{ error.NoDevice, error.Gid, error.Device, error.QueryPort, error.QueryGid, error.Port, error.Pd, error.Cq, error.Qp, error.Mr, error.Init, error.Alloc, error.Numa, error.NoGDR, error.Clock, error.NoLid, error.PortDown, error.LocalWc, error.LocalPost, error.LocalPoll };
    for (setup) |e| {
        try std.testing.expect(!isConnectivity(e));
        const rc = verbsRC(e);
        try std.testing.expect(rc != 4 and rc != 5 and rc != 12);
    }
}

test "verbsRC keeps the documented codes" {
    const cases = [_]struct { anyerror, i32 }{
        .{ error.NoDevice, 2 },
        .{ error.Pd, 3 },
        .{ error.SomethingNew, 3 },
        .{ error.LocalWc, 3 },
        .{ error.Timeout, 4 },
        .{ error.Rtr, 5 },
        .{ error.Rts, 5 },
        .{ error.Wc, 5 },
        .{ error.Post, 5 },
        .{ error.Poll, 5 },
        .{ error.NoGDR, 6 },
        .{ error.Gid, 7 },
        .{ error.NoLid, 8 },
        .{ error.PortDown, 9 },
        .{ error.Port, 10 },
        .{ error.Device, 11 },
        .{ error.QueryPort, 11 },
        .{ error.QueryGid, 11 },
        .{ error.Connect, 12 },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], verbsRC(c[0]));
}
