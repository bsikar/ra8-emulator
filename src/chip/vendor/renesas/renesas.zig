//! Renesas MCU silicon definitions and vendor peripherals.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const ra4t1 = @import("ra4t1/ra4t1.zig");
const ra4t1_machine = @import("ra4t1/machine.zig");
const ra4t1_snapshot = @import("ra4t1/snapshot.zig");
pub const ra8d2 = @import("ra8d2.zig");
pub const ra8e1 = @import("ra8e1/ra8e1.zig");
pub const ra8p1 = @import("ra8p1.zig");

const catalog = chip_root.core.machine.catalog;

const renesas = @This();

test "vendor.renesas machines match catalog re-exports" {
    try std.testing.expectEqualStrings(catalog.ra8d2.name, renesas.ra8d2.machine.name);
    try std.testing.expectEqualStrings(catalog.ra8d2.label, renesas.ra8d2.machine.label);
    try std.testing.expectEqual(catalog.ra8d2.part, renesas.ra8d2.machine.part);
    try std.testing.expectEqual(catalog.ra8d2.memory, renesas.ra8d2.machine.memory);

    try std.testing.expectEqualStrings(catalog.ra8e1.name, renesas.ra8e1.machine.name);
    try std.testing.expectEqualStrings(catalog.ra8e1.label, renesas.ra8e1.machine.label);
    try std.testing.expectEqual(catalog.ra8e1.part, renesas.ra8e1.machine.part);
    try std.testing.expectEqual(catalog.ra8e1.memory, renesas.ra8e1.machine.memory);
    try std.testing.expectEqual(@as(u32, 0x4001_C100), renesas.ra8e1.fcache.win_base);

    try std.testing.expectEqualStrings(catalog.ra8p1.name, renesas.ra8p1.machine.name);
    try std.testing.expectEqualStrings(catalog.ra8p1.label, renesas.ra8p1.machine.label);
    try std.testing.expectEqual(catalog.ra8p1.part, renesas.ra8p1.machine.part);
    try std.testing.expectEqual(catalog.ra8p1.memory, renesas.ra8p1.machine.memory);

    try std.testing.expectEqualStrings(catalog.ra4t1.name, renesas.ra4t1.machine.name);
    try std.testing.expectEqualStrings(catalog.ra4t1.label, renesas.ra4t1.machine.label);
    try std.testing.expectEqual(catalog.ra4t1.part, renesas.ra4t1.machine.part);
    try std.testing.expectEqual(catalog.ra4t1.memory, renesas.ra4t1.machine.memory);
    try std.testing.expectEqual(@as(usize, 1), renesas.ra4t1.machine.aliases.len);
    try std.testing.expectEqualStrings("fpb-ra4t1", renesas.ra4t1.machine.aliases[0]);
}

test {
    _ = ra4t1;
    _ = ra4t1_machine;
    _ = ra4t1_snapshot;
    _ = ra8d2;
    _ = ra8e1;
    _ = ra8p1;
}
