//! Renesas RA8D2 dual-core MCU definition (Cortex-M85 primary, Cortex-M33 secondary).
const std = @import("std");

const cores = @import("../../core/part/cores.zig");
const Machine = @import("../../core/machine/machine.zig").Machine;
const memory = @import("../../core/machine/memory.zig");

const chip_root = @import("../../root.zig");

pub const machine: Machine = .{
    .name = "ra8d2",
    .label = "RA8D2",
    .cores = .{ .primary = cores.cpu0, .second = cores.cpu1 },
    .memory = &memory.ra8,
    .part = .ra8d2,
};

const cpuid = chip_root.periph.cpuid;

const machine_mem = chip_root.core.machine.memory;

const test_ra8d2 = @This();

test "vendor.renesas.ra8d2 defines dual-core RA8D2 without NPU" {
    const m = test_ra8d2.machine;
    try std.testing.expectEqualStrings("ra8d2", m.name);
    try std.testing.expectEqualStrings("RA8D2", m.label);
    try std.testing.expectEqual(@as(usize, 0), m.aliases.len);
    try std.testing.expectEqual(chip_root.core.part.Part.ra8d2, m.part);
    try std.testing.expectEqual(&machine_mem.ra8, m.memory);
    try std.testing.expect(m.hasSecond());
    try std.testing.expect(!m.hasNpu());
    try std.testing.expectEqual(cpuid.cpu0, m.primary().cpuid);
    const cpu0 = m.core(.cpu0) orelse return error.TestUnexpectedResult;
    const cpu1 = m.core(.cpu1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(cpuid.cpu0, cpu0.cpuid);
    try std.testing.expectEqual(cpuid.cpu1, cpu1.cpuid);
    try std.testing.expectEqual(machine_mem.PeripheralSet.ra8_dual, m.memory.resolvedPeripherals());
}
