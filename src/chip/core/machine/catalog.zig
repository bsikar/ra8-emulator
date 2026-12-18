//! The machines the command line can name (RA8EMU-1342). An unknown name
//! is refused rather than quietly falling back to a default.
const std = @import("std");

const generic = @import("generic.zig");
const hx6538_machine = @import("../../vendor/himax/hx6538/machine.zig").machine;
const Machine = @import("machine.zig").Machine;
const Part = @import("../part/part.zig").Part;
const renesas = @import("../../vendor/renesas/renesas.zig");

const chip_root = @import("../../root.zig");

/// The EK-RA8D2's part, and the default: a Cortex-M85 CPU0 and a
/// Cortex-M33 CPU1.
pub const ra8d2 = renesas.ra8d2.machine;

/// The RA8P1: the RA8D2's cores and map, with the Ethos-U55.
pub const ra8p1 = renesas.ra8p1.machine;

/// Minimal single-core Cortex-M33 with SCS, flash, and SRAM only.
pub const cortex_m33 = generic.cortex_m33;

/// Minimal single-core Cortex-M55 with SCS, flash, and SRAM only.
pub const cortex_m55 = generic.cortex_m55;

/// Minimal single-core Cortex-M85 with SCS, flash, and SRAM only.
pub const cortex_m85 = generic.cortex_m85;

/// Single-core Cortex-M85 RA8E1 MCU machine profile.
pub const ra8e1 = renesas.ra8e1.machine;

/// Renesas RA4T1 (R7FA4T1BB3CFM, sole primary Cortex-M33 r0p4, alias `fpb-ra4t1`).
pub const ra4t1 = renesas.ra4t1.machine;

/// Himax HX6538 / Seeed Grove Vision AI V2 dual-Cortex-M55 machine.
pub const hx6538 = hx6538_machine;

pub const all = [_]*const Machine{ &ra8d2, &ra8p1, &ra8e1, &ra4t1, &hx6538, &cortex_m33, &cortex_m55, &cortex_m85 };

/// The machine called `name` (canonical name or alias) in `machines`, or null
/// when absent.
pub fn findIn(machines: []const *const Machine, name: []const u8) ?*const Machine {
    for (machines) |machine| {
        if (matches(machine, name)) return machine;
    }
    return null;
}

fn matches(machine: *const Machine, name: []const u8) bool {
    if (std.mem.eql(u8, machine.name, name)) return true;
    for (machine.aliases) |alias| {
        if (std.mem.eql(u8, alias, name)) return true;
    }
    return false;
}

/// The machine called `name`, or null for one this emulator does not model.
pub fn find(name: []const u8) ?*const Machine {
    return findIn(&all, name);
}

/// The shipped dual-core machine for `which`.
pub fn ofPart(which: Part) *const Machine {
    return switch (which) {
        .ra8d2 => &ra8d2,
        .ra8p1 => &ra8p1,
    };
}

const catalog = @This();

const cpuid = chip_root.periph.cpuid;

test "catalog machines resolve by exact name and alias, and refuse unknown names" {
    try std.testing.expectEqual(&catalog.ra8d2, catalog.find("ra8d2").?);
    try std.testing.expectEqual(&catalog.ra8p1, catalog.find("ra8p1").?);
    try std.testing.expectEqual(&catalog.ra8e1, catalog.find("ra8e1").?);
    try std.testing.expectEqual(&catalog.ra8e1, catalog.find("fpb-ra8e1").?);
    try std.testing.expectEqual(&catalog.ra4t1, catalog.find("ra4t1").?);
    try std.testing.expectEqual(&catalog.ra4t1, catalog.find("fpb-ra4t1").?);
    try std.testing.expectEqual(&catalog.hx6538, catalog.find("hx6538").?);
    try std.testing.expectEqual(&catalog.hx6538, catalog.find("grove-vision-ai-v2").?);
    try std.testing.expectEqual(&catalog.cortex_m33, catalog.find("cortex-m33").?);
    try std.testing.expectEqual(&catalog.cortex_m55, catalog.find("cortex-m55").?);
    try std.testing.expectEqual(&catalog.cortex_m85, catalog.find("cortex-m85").?);
    try std.testing.expectEqual(@as(?*const chip_root.core.machine.Machine, null), catalog.find("RA8D2"));
    try std.testing.expectEqual(@as(?*const chip_root.core.machine.Machine, null), catalog.find("FPB-RA8E1"));
    try std.testing.expectEqual(@as(?*const chip_root.core.machine.Machine, null), catalog.find("RA4T1"));
    try std.testing.expectEqual(@as(?*const chip_root.core.machine.Machine, null), catalog.find("FPB-RA4T1"));
    try std.testing.expectEqual(@as(?*const chip_root.core.machine.Machine, null), catalog.find("unknown"));
    try std.testing.expectEqual(@as(?*const chip_root.core.machine.Machine, null), catalog.find(""));
}

test "catalog machines carry accurate core topologies and NPU capability" {
    for ([_]*const chip_root.core.machine.Machine{ &catalog.ra8d2, &catalog.ra8p1 }) |m| {
        try std.testing.expect(m.hasSecond());
        try std.testing.expectEqual(cpuid.cpu0, m.primary().cpuid);
        try std.testing.expectEqual(cpuid.cpu1, m.core(.cpu1).?.cpuid);
        try std.testing.expect(m.primary().has(.v8_1m));
        try std.testing.expect(!m.core(.cpu1).?.has(.v8_1m));
    }
    try std.testing.expect(!catalog.ra8d2.hasNpu());
    try std.testing.expect(catalog.ra8p1.hasNpu());
    try std.testing.expect(!catalog.ra8e1.hasSecond());
    try std.testing.expect(!catalog.ra8e1.hasNpu());
    try std.testing.expectEqual(@as(u32, 0x410F_D232), catalog.ra8e1.primary().cpuid);
    try std.testing.expect(!catalog.ra4t1.hasSecond());
    try std.testing.expect(!catalog.ra4t1.hasNpu());
    try std.testing.expectEqual(@as(u32, 0x410F_D214), catalog.ra4t1.primary().cpuid);
    try std.testing.expect(catalog.hx6538.hasSecond());
    try std.testing.expect(!catalog.hx6538.hasNpu());
    try std.testing.expect(!catalog.cortex_m33.hasSecond());
    try std.testing.expect(!catalog.cortex_m85.hasSecond());
}

test "cortex-m33 and cortex-m85 are single-core machines without CPU1 or NPU" {
    try std.testing.expect(!catalog.cortex_m33.hasSecond());
    try std.testing.expectEqual(@as(?chip_root.core.machine.Core, null), catalog.cortex_m33.core(.cpu1));
    try std.testing.expectEqual(cpuid.word(cpuid.partno.cortex_m33), catalog.cortex_m33.primary().cpuid);
    try std.testing.expect(!catalog.cortex_m33.primary().has(.v8_1m));
    try std.testing.expect(!catalog.cortex_m33.hasNpu());

    try std.testing.expect(!catalog.cortex_m55.hasSecond());
    try std.testing.expectEqual(@as(?chip_root.core.machine.Core, null), catalog.cortex_m55.core(.cpu1));
    try std.testing.expectEqual(
        cpuid.wordAt(cpuid.partno.cortex_m55, .{ .variant = 1, .patch = 1 }),
        catalog.cortex_m55.primary().cpuid,
    );
    try std.testing.expect(catalog.cortex_m55.primary().has(.v8_1m));
    try std.testing.expect(catalog.cortex_m55.primary().has(.mve));
    try std.testing.expect(!catalog.cortex_m55.primary().has(.pacbti));
    try std.testing.expect(!catalog.cortex_m55.hasNpu());

    try std.testing.expect(!catalog.cortex_m85.hasSecond());
    try std.testing.expectEqual(@as(?chip_root.core.machine.Core, null), catalog.cortex_m85.core(.cpu1));
    try std.testing.expectEqual(cpuid.word(cpuid.partno.cortex_m85), catalog.cortex_m85.primary().cpuid);
    try std.testing.expect(catalog.cortex_m85.primary().has(.v8_1m));
    try std.testing.expect(!catalog.cortex_m85.hasNpu());
}

test "findIn matches machine aliases without loosening case or unknown lookup" {
    const t_Machine = chip_root.core.machine.Machine;
    const aliased: t_Machine = .{
        .name = "sample-mcu",
        .aliases = &.{ "sample-kit-v1", "sample-board" },
        .label = "Sample MCU",
        .cores = .{ .primary = catalog.cortex_m33.primary() },
        .memory = catalog.cortex_m33.memory,
        .part = .ra8d2,
    };
    const entries = [_]*const t_Machine{&aliased};

    try std.testing.expectEqual(&aliased, catalog.findIn(&entries, "sample-mcu").?);
    try std.testing.expectEqual(&aliased, catalog.findIn(&entries, "sample-kit-v1").?);
    try std.testing.expectEqual(&aliased, catalog.findIn(&entries, "sample-board").?);
    try std.testing.expectEqual(@as(?*const t_Machine, null), catalog.findIn(&entries, "Sample-Kit-V1"));
    try std.testing.expectEqual(@as(?*const t_Machine, null), catalog.findIn(&entries, "other"));
}
