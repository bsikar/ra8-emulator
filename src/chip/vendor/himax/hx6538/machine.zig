//! Himax HX6538 (Seeed Grove Vision AI V2) machine description.
//!
//! Models dual Cortex-M55 contexts (`cm55m` 400 MHz + `cm55s` 150 MHz),
//! the pinned SDK/datasheet ITCM/BootROM/DTCM/SRAM0..2/QSPI/PPB memory map
//! and bit-28 aliases, inverted HX bit-28 IDAU polarity, documented SCU,
//! Mailbox, DW APB UART0..2, and Arm CMSDK Timer0..8 blocks, and
//! `.unknown_mmio = .fault`. Runs in loader-established RAM/TCM/XIP fixture
//! mode (no BootROM emulation). Ethos-U55 (`0x4302_0000`, 64 MAC/cycle) is
//! intentionally excluded (`hasNpu() == false`, faulting on MMIO access)
//! until separately qualified against physical Seeed 101021112 hardware.
const std = @import("std");

const core = @import("../../../core/machine/core.zig");
const cpuid = @import("../../../periph/cpuid.zig");
const hx_periph = @import("hx6538.zig");
const Machine = @import("../../../core/machine/machine.zig").Machine;
const memmap = @import("../../../core/memmap.zig");
const memory = @import("../../../core/machine/memory.zig");

const chip_root = @import("../../../root.zig");

pub const regions = [_]memory.Region{
    .{
        .name = "ITCM",
        .base = 0x0000_0000,
        .size = 0x0004_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
        .track_code = true,
    },
    .{
        .name = "BootROM",
        .base = 0x0800_0000,
        .size = 0x0001_0000,
        .perms = .{ .read = true, .write = false, .exec = true },
        .shared = true,
    },
    .{
        .name = "DTCM",
        .base = 0x2000_0000,
        .size = 0x0004_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
        .track_code = true,
    },
    .{
        .name = "SRAM0",
        .base = 0x2400_0000,
        .size = 0x0010_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
        .shared = true,
        .track_code = true,
        .role = .sram,
    },
    .{
        .name = "SRAM1",
        .base = 0x2410_0000,
        .size = 0x0010_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
        .shared = true,
        .track_code = true,
    },
    .{
        .name = "SRAM2",
        .base = 0x2600_0000,
        .size = 0x0006_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
        .shared = true,
        .track_code = true,
    },
    .{
        .name = "QSPI",
        .base = 0x2A00_0000,
        .size = 0x0100_0000,
        .perms = .{ .read = true, .write = false, .exec = true },
        .shared = true,
        .role = .flash,
    },
    .{
        .name = "PPB",
        .base = memmap.ppb_base,
        .size = memmap.ppb_size,
        .perms = .{ .read = true, .write = true, .exec = false },
        .role = .ppb,
    },
};

pub const aliases = [_]memory.Alias{
    .{
        .name = "ITCM_S",
        .view = 0x1000_0000,
        .of = 0x0000_0000,
        .size = 0x0004_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
    },
    .{
        .name = "BootROM_S",
        .view = 0x1800_0000,
        .of = 0x0800_0000,
        .size = 0x0001_0000,
        .perms = .{ .read = true, .write = false, .exec = true },
    },
    .{
        .name = "DTCM_S",
        .view = 0x3000_0000,
        .of = 0x2000_0000,
        .size = 0x0004_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
    },
    .{
        .name = "SRAM0_S",
        .view = 0x3400_0000,
        .of = 0x2400_0000,
        .size = 0x0010_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
    },
    .{
        .name = "SRAM1_S",
        .view = 0x3410_0000,
        .of = 0x2410_0000,
        .size = 0x0010_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
    },
    .{
        .name = "SRAM2_S",
        .view = 0x3600_0000,
        .of = 0x2600_0000,
        .size = 0x0006_0000,
        .perms = .{ .read = true, .write = true, .exec = true },
    },
    .{
        .name = "QSPI_S",
        .view = 0x3A00_0000,
        .of = 0x2A00_0000,
        .size = 0x0100_0000,
        .perms = .{ .read = true, .write = false, .exec = true },
    },
};

pub const mmio = [_]memory.MmioWindow{
    .{ .base = 0x5000_0000, .size = 0x1000_0000, .ns_alias = 0x4000_0000 },
};

pub const memory_map: memory.MemoryMap = .{
    .regions = &regions,
    .aliases = &aliases,
    .mmio = &mmio,
    .unknown_mmio = .fault,
    .idau = .{ .answerFn = hx_periph.idau.callbackFn },
    .attach_ra8_blocks = false,
    .peripheral_set = .hx6538,
    .has_external = false,
    .allow_extra_pages = false,
};

const m55_revision: cpuid.Revision = .{ .variant = 0, .patch = 1 };

const m55_scs: core.scs.ScsConfig = .{
    .irq_lines = hx_periph.irqs.lines,
    .prio_bits = 3,
    .sau_regions = 8,
    .mpu_regions_s = 8,
    .mpu_regions_ns = 8,
    .dwt_comparators = 4,
    .fpb_code = 8,
    .init_vtor = 0x1000_0000,
    .syst_calib = 0,
};

pub const cm55m = core.cortexM55(.{
    .security = true,
    .fpu = .double,
    .mve = true,
    .lob = true,
    .fp16 = true,
    .cache = true,
    .systicks = 2,
    .revision = m55_revision,
    .scs = m55_scs,
});

pub const cm55s = core.cortexM55(.{
    .security = true,
    .fpu = .double,
    .mve = true,
    .lob = true,
    .fp16 = true,
    .cache = true,
    .systicks = 2,
    .revision = m55_revision,
    .scs = m55_scs,
});

pub const machine: Machine = .{
    .name = "hx6538",
    .label = "HX6538",
    .aliases = &.{"grove-vision-ai-v2"},
    .cores = .{ .primary = cm55m, .second = cm55s },
    .memory = &memory_map,
    .part = .ra8d2,
    .npu_enabled = false,
    .peripherals = .hx6538,
    .cpu0_hz = 400_000_000,
    .cpu1_hz = 150_000_000,
    .source = "HX6538-A-DS V01, WE2 SDK WE2_device_addr.h/WE2_ARMCM55.h " ++
        "(loader RAM/TCM mode, no BootROM, U55 @0x43020000 unimplemented; " ++
        "r0p1/r1p1 and FP32/FP64 pending bench read)",
};

const test_cpuid = chip_root.periph.cpuid;

const Guest = chip_root.core.cpu.memory.guest.Guest;

const hx = @This();

const Store = chip_root.core.cpu.memory.store.Store;

test "HX6538 configures dual Cortex-M55 cores with WE2 SCS/DWT/FPB limits and no NPU" {
    const m = &hx.machine;
    try std.testing.expectEqualStrings("hx6538", m.name);
    try std.testing.expect(m.hasSecond());
    try std.testing.expect(!m.hasNpu());
    try std.testing.expectEqual(@as(u32, 400_000_000), m.cpu0_hz);
    try std.testing.expectEqual(@as(u32, 150_000_000), m.cpu1_hz);

    for ([_]chip_root.core.machine.Core{ m.primary(), m.core(.cpu1).? }) |t_core| {
        try std.testing.expectEqual(@as(u12, test_cpuid.partno.cortex_m55), test_cpuid.part(t_core.cpuid));
        try std.testing.expect(t_core.has(.v8_1m));
        try std.testing.expect(t_core.has(.mve));
        try std.testing.expect(t_core.has(.lob));
        try std.testing.expect(!t_core.has(.pacbti));
        try std.testing.expectEqual(@as(u16, 224), t_core.scs.irq_lines);
        try std.testing.expectEqual(@as(u4, 3), t_core.scs.prio_bits);
        try std.testing.expectEqual(@as(u4, 4), t_core.dwtComparators());
        try std.testing.expectEqual(@as(u5, 8), t_core.scs.fpb_code);
        try std.testing.expectEqual(@as(u8, 8), t_core.scs.sau_regions);
    }
}

test "HX6538 Store maps bit-28 aliases, keeps ITCM/DTCM private, and shares SRAM across cores" {
    var cpu0 = try Store.initFor(null, &hx.memory_map);
    defer cpu0.deinit();
    var cpu1 = try Store.init(&cpu0);
    defer cpu1.deinit();
    const g0: Guest = .{ .store = &cpu0 };
    const g1: Guest = .{ .store = &cpu1 };

    // ITCM and DTCM are core-private with bit-28 Secure aliases.
    try g0.writeWord(0x0000_0020, 0x1111_2222);
    try g1.writeWord(0x1000_0020, 0x3333_4444);
    try std.testing.expectEqual(@as(u32, 0x1111_2222), try g0.readWord(0x1000_0020));
    try std.testing.expectEqual(@as(u32, 0x3333_4444), try g1.readWord(0x0000_0020));

    try g0.writeWord(0x3000_0040, 0xAAAA_5555);
    try std.testing.expectEqual(@as(u32, 0xAAAA_5555), try g0.readWord(0x2000_0040));
    try std.testing.expectEqual(@as(u32, 0), try g1.readWord(0x2000_0040));

    // SRAM0..2 are shared across CM55M and CM55S across bit-28 aliases.
    try g0.writeWord(0x3400_0100, 0xDEAD_C0DE);
    try std.testing.expectEqual(@as(u32, 0xDEAD_C0DE), try g1.readWord(0x2400_0100));
    try g1.writeWord(0x2410_0100, 0xBEEF_F00D);
    try std.testing.expectEqual(@as(u32, 0xBEEF_F00D), try g0.readWord(0x3410_0100));
    try g0.writeWord(0x3600_0200, 0xCAFE_1234);
    try std.testing.expectEqual(@as(u32, 0xCAFE_1234), try g1.readWord(0x2600_0200));

    // BootROM & QSPI are read-only on normal stores and fault outside mapped space.
    try std.testing.expectError(error.Unmapped, g0.write(0x2A00_0000, &.{ 1, 2, 3, 4 }));
    try std.testing.expectError(error.Unmapped, g0.readWord(0x2430_0000));
}
