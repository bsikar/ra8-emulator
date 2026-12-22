//! Fixed-cadence instruction widths at an image core-clock rate.
const std = @import("std");

const clocks = @import("ra8_chip").periph.clocks;

pub fn instructions(cycles: u64, hz: u64, remainder: u64) u64 {
    if (hz == 0) return 0;
    const fixed_hz = clocks.timebase.default_hz;
    var whole = std.math.mul(u64, cycles / hz, fixed_hz) catch return std.math.maxInt(u64);
    const rest = std.math.mul(u64, cycles % hz, fixed_hz) catch return std.math.maxInt(u64);
    if (rest >= remainder) {
        const delta = rest - remainder;
        const partial = if (delta == 0) 0 else (delta - 1) / hz + 1;
        return std.math.add(u64, whole, partial) catch std.math.maxInt(u64);
    }
    whole -|= (remainder - rest) / hz;
    return whole;
}

test "zero clock rate returns zero without dividing by zero" {
    try std.testing.expectEqual(@as(u64, 0), instructions(1_000, 0, 0));
    try std.testing.expectEqual(@as(u64, 0), instructions(1_000, 0, 500));
    try std.testing.expectEqual(@as(u64, 0), instructions(0, 0, 0));
}

test "clock rate scaling rounds partial instructions up and handles remainder" {
    const fixed_hz = clocks.timebase.default_hz;
    try std.testing.expectEqual(@as(u64, 10), instructions(10, fixed_hz, 0));
    try std.testing.expectEqual(@as(u64, 2), instructions(1, fixed_hz / 2, 0));
    try std.testing.expectEqual(@as(u64, 1), instructions(1, fixed_hz * 3, 0));
    try std.testing.expectEqual(@as(u64, 0), instructions(1, fixed_hz * 2, fixed_hz));
    try std.testing.expectEqual(std.math.maxInt(u64), instructions(std.math.maxInt(u64), 1, 0));
}
