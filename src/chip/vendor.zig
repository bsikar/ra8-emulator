//! Vendor-specific MCU and SoC machine definitions and peripherals (ADR 0004).
const std = @import("std");

pub const himax = @import("vendor/himax/himax.zig");
pub const renesas = @import("vendor/renesas/renesas.zig");

const vendor = @This();

test "chip.vendor exports Renesas and Himax namespaces" {
    try std.testing.expectEqualStrings("ra4t1", vendor.renesas.ra4t1.machine.name);
    try std.testing.expectEqualStrings("ra8d2", vendor.renesas.ra8d2.machine.name);
    try std.testing.expectEqualStrings("ra8e1", vendor.renesas.ra8e1.machine.name);
    try std.testing.expectEqualStrings("ra8p1", vendor.renesas.ra8p1.machine.name);
    try std.testing.expectEqualStrings("hx6538", vendor.himax.hx6538.machine.machine.name);
}

test {
    _ = himax;
    _ = renesas;
}
