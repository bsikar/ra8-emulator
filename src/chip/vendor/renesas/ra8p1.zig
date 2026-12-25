//! Renesas RA8P1 dual-core MCU definition (RA8D2 cores and memory map plus Ethos-U55 NPU).
const std = @import("std");

const cores = @import("../../core/part/cores.zig");
const Machine = @import("../../core/machine/machine.zig").Machine;
const memory = @import("../../core/machine/memory.zig");

const chip_root = @import("../../root.zig");

pub const machine: Machine = .{
    .name = "ra8p1",
    .label = "RA8P1",
    .cores = .{ .primary = cores.cpu0, .second = cores.cpu1 },
    .memory = &memory.ra8,
    .part = .ra8p1,
};

/// Silicon capacities and board-supported memory limits for RA8P1
/// (R7KA8P1KFLCAC), aligned with RA8P1 HUM R01UH1064EJ0130 Sec 2.1.1
/// (pp. 111-112), Sec 2.16.1.1 Table 2.34 (p. 160), and firmware
/// `ra8_board_ra8p1_limit_t` (RA8FW-336, RA8EMU-1373).
pub const limits = struct {
    pub const mram_bytes: u32 = 0x0010_0000;
    pub const user_sram_bytes: u32 = 0x001A_0000;
    pub const sram_island_bytes: u32 = 0x0020_0000;
    pub const m85_itcm_bytes: u32 = 0x0002_0000;
    pub const m85_dtcm_bytes: u32 = 0x0002_0000;
    pub const m85_icache_bytes: u32 = 0x0000_4000;
    pub const m85_dcache_bytes: u32 = 0x0000_4000;
    pub const m33_ctcm_bytes: u32 = 0x0001_0000;
    pub const m33_stcm_bytes: u32 = 0x0001_0000;
    pub const m33_ccache_bytes: u32 = 0x0000_4000;
    pub const m33_scache_bytes: u32 = 0x0000_4000;
    pub const m85_tcm_floor_bytes: u32 = 0x0001_0000;
    pub const sram0_bytes: u32 = 0x000F_FF00;
    pub const noinit_bytes: u32 = 0x0000_0100;
    pub const ns_sram_bytes: u32 = 0x000A_0000;
    const cpu1_mram_bytes: u32 = 0x0004_0000;
    const cpu1_sram_bytes: u32 = 0x0001_0000;
    pub const sdram_bytes: u32 = 0x0400_0000;
};

const cpuid = chip_root.periph.cpuid;

const machine_mem = chip_root.core.machine.memory;

const memmap = chip_root.core.memmap;

const part_map = chip_root.core.part.map;

const test_ra8p1 = @This();

test "vendor.renesas.ra8p1 defines dual-core RA8P1 with NPU" {
    const m = test_ra8p1.machine;
    try std.testing.expectEqualStrings("ra8p1", m.name);
    try std.testing.expectEqualStrings("RA8P1", m.label);
    try std.testing.expectEqual(@as(usize, 0), m.aliases.len);
    try std.testing.expectEqual(chip_root.core.part.Part.ra8p1, m.part);
    try std.testing.expectEqual(&machine_mem.ra8, m.memory);
    try std.testing.expect(m.hasSecond());
    try std.testing.expect(m.hasNpu());
    try std.testing.expectEqual(cpuid.cpu0, m.primary().cpuid);
    const cpu0 = m.core(.cpu0) orelse return error.TestUnexpectedResult;
    const cpu1 = m.core(.cpu1) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(cpuid.cpu0, cpu0.cpuid);
    try std.testing.expectEqual(cpuid.cpu1, cpu1.cpuid);
}

test "vendor.renesas.ra8p1 limits match HUM R01UH1064EJ0130 and part geometry" {
    const lim = test_ra8p1.limits;
    const geom = part_map.of(.ra8p1);
    try std.testing.expectEqual(geom.mram_bytes, lim.mram_bytes);
    try std.testing.expectEqual(geom.sram_bytes, lim.user_sram_bytes);
    try std.testing.expectEqual(geom.sramIslandBytes(), lim.sram_island_bytes);
    try std.testing.expectEqual(geom.cpu0_tcm_bank_bytes, lim.m85_itcm_bytes);
    try std.testing.expectEqual(geom.cpu0_tcm_bank_bytes, lim.m85_dtcm_bytes);
    try std.testing.expectEqual(geom.cpu0_tcm_floor_bytes, lim.m85_tcm_floor_bytes);
    try std.testing.expectEqual(geom.cpu0_cache_bank_bytes, lim.m85_icache_bytes);
    try std.testing.expectEqual(geom.cpu0_cache_bank_bytes, lim.m85_dcache_bytes);
    try std.testing.expectEqual(geom.cpu1_tcm_bank_bytes, lim.m33_ctcm_bytes);
    try std.testing.expectEqual(geom.cpu1_tcm_bank_bytes, lim.m33_stcm_bytes);
    try std.testing.expectEqual(geom.cpu1_cache_bank_bytes, lim.m33_ccache_bytes);
    try std.testing.expectEqual(geom.cpu1_cache_bank_bytes, lim.m33_scache_bytes);
    try std.testing.expectEqual(@as(u32, 0x0010_0000), lim.sram0_bytes + lim.noinit_bytes);
    try std.testing.expectEqual(lim.user_sram_bytes, lim.sram0_bytes + lim.noinit_bytes + lim.ns_sram_bytes);
    try std.testing.expect(lim.cpu1_sram_bytes <= lim.ns_sram_bytes);
    try std.testing.expect(lim.cpu1_mram_bytes <= lim.mram_bytes);
    try std.testing.expect(lim.user_sram_bytes <= lim.sram_island_bytes);
    try std.testing.expect(lim.m85_tcm_floor_bytes <= lim.m85_itcm_bytes);
    try std.testing.expect(lim.m85_tcm_floor_bytes <= lim.m85_dtcm_bytes);
    try std.testing.expect(std.math.isPowerOfTwo(lim.m85_icache_bytes));
    try std.testing.expect(std.math.isPowerOfTwo(lim.m33_ccache_bytes));
    try std.testing.expectEqual(memmap.sdram_end - memmap.sdram_base, lim.sdram_bytes);
}
