//! Eq. 1 (NSDI'23) solved for bandwidth, and the percentile of the timed
//! iterations, for the live probes. The `--sim` world is modelled in Go only
//! (internal/sim): nothing in this library returns a simulated reading.
const std = @import("std");

pub fn bandwidthBps(size_bytes: u64, lat_large_ns: u64, lat_small_ns: u64) u64 {
    if (lat_large_ns <= lat_small_ns) return 0;
    const dt = lat_large_ns - lat_small_ns;
    return (size_bytes * 8 * 1_000_000_000) / dt;
}

pub fn percentile(samples: []u64, pct: u8) u64 {
    if (samples.len == 0) return 0;
    std.mem.sort(u64, samples, {}, std.sort.asc(u64));
    const idx = @min(samples.len - 1, ((samples.len - 1) * @as(usize, pct)) / 100);
    return samples[idx];
}

test "eq1 recovers bandwidth" {
    // 128 KiB takes 5322 ns at 197 Gb/s, on top of 1000 ns of fixed latency.
    const bw: u64 = 197_000_000_000;
    const got = bandwidthBps(128 * 1024, 6322, 1000);
    const err = @abs(@as(i64, @intCast(got)) - @as(i64, @intCast(bw)));
    try std.testing.expect(err < @as(i64, @intCast(bw / 100)));
}

test "a large message no slower than a small one gives no bandwidth" {
    try std.testing.expectEqual(@as(u64, 0), bandwidthBps(128 * 1024, 1000, 1000));
    try std.testing.expectEqual(@as(u64, 0), bandwidthBps(128 * 1024, 999, 1000));
}

test "percentile" {
    var none = [_]u64{};
    try std.testing.expectEqual(@as(u64, 0), percentile(&none, 50));
    var s = [_]u64{ 5, 1, 4, 2, 3 };
    try std.testing.expectEqual(@as(u64, 3), percentile(&s, 50));
    try std.testing.expectEqual(@as(u64, 4), percentile(&s, 99));
}
