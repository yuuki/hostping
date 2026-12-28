const std = @import("std");

var threaded: std.Io.Threaded = .init_single_threaded;

pub fn io() std.Io {
    return threaded.io();
}

/// readErrno reads the start of a file with one read(2), which is how sysfs
/// serves an attribute. Returns the byte count, or the negated errno. It does
/// not go through std.Io, which reports a sysfs attribute's EINVAL as a
/// programming error and drops the number.
pub fn readErrno(path: [*:0]const u8, buf: []u8) isize {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return -@as(isize, std.c._errno().*);
    defer _ = std.c.close(fd);
    const n = std.c.read(fd, buf.ptr, buf.len);
    return if (n < 0) -@as(isize, std.c._errno().*) else n;
}

pub fn nowNs() u64 {
    const ns = std.Io.Clock.now(.real, io()).toNanoseconds();
    return if (ns <= 0) 0 else @intCast(ns);
}

test "a failed read keeps its errno" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 0), readErrno("/dev/null", &buf));
    try std.testing.expectEqual(@as(isize, 8), readErrno("/dev/zero", &buf));
    try std.testing.expectEqual(@as(isize, -2), readErrno("/hostping_absent", &buf)); // ENOENT
    try std.testing.expectEqual(@as(isize, -21), readErrno("/", &buf)); // EISDIR
}
