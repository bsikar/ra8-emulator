//! Himax microcontroller families.
const std = @import("std");

pub const hx6538 = @import("hx6538/hx6538.zig");

const himax = @This();

test "Himax vendor namespace exposes HX6538 peripherals and machine" {
    try std.testing.expectEqual(@as(u16, 224), himax.hx6538.irqs.lines);
    try std.testing.expectEqualStrings("hx6538", himax.hx6538.machine.machine.name);
}

test {
    _ = hx6538;
}
