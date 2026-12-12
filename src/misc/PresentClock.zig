//! Virtual 60 Hz MSC, independent of repaint count. Not physical vblank.
const std = @import("std");
pub fn msc(ust: u64) u64 {
    return (ust / 1_000_000) * 60 + (ust % 1_000_000) * 60 / 1_000_000;
}
pub fn valid(divisor: u64, remainder: u64) bool {
    return if (divisor == 0) remainder == 0 else remainder < divisor;
}
/// A future explicit target takes precedence. For a past target, schedule
/// the next matching refresh (or current refresh for an immediate request).
pub fn deadline(now: u64, target: u64, divisor: u64, remainder: u64, immediate: bool) u64 {
    if (target > now) return target;
    if (immediate) return now;
    const start = now +| 1;
    if (divisor == 0) return start;
    const phase = start % divisor;
    const delta = if (phase <= remainder) remainder - phase else divisor - (phase - remainder);
    return start +| delta;
}
test "virtual MSC and scheduling" {
    try std.testing.expectEqual(@as(u64, 60), msc(1_000_000));
    try std.testing.expectEqual(@as(u64, 61), msc(1_020_000));
    try std.testing.expectEqual(@as(u64, 20), deadline(10, 20, 3, 1, false));
    try std.testing.expectEqual(@as(u64, 13), deadline(10, 0, 3, 1, false));
    try std.testing.expectEqual(@as(u64, 10), deadline(10, 0, 3, 1, true));
    try std.testing.expectEqual(@as(u64, 11), deadline(10, 0, 0, 0, false));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), deadline(std.math.maxInt(u64), 0, 0, 0, false));
    try std.testing.expect(!valid(0, 1));
    try std.testing.expect(!valid(3, 3));
}
