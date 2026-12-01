//! Covers src/chip/vendor/renesas/ra8p1.zig: Renesas RA8P1 dual-core MCU machine.
const std = @import("std");
const ra8 = @import("ra8");

const cpuid = ra8.chip.periph.cpuid;
const machine_mem = ra8.chip.core.machine.memory;
const memmap = ra8.chip.core.memmap;
const part_map = ra8.chip.core.part.map;
const ra8p1 = ra8.chip.vendor.renesas.ra8p1;

test "vendor.renesas.ra8p1 defines dual-core RA8P1 with NPU" {
    const m = ra8p1.machine;
    try std.testing.expectEqualStrings("ra8p1", m.name);
    try std.testing.expectEqualStrings("RA8P1", m.label);
    try std.testing.expectEqual(@as(usize, 0), m.aliases.len);
    try std.testing.expectEqual(ra8.chip.core.part.Part.ra8p1, m.part);
    try std.testing.expectEqual(&machine_mem.ra8, m.memory);
    try std.testing.expect(m.hasSecond());
    try std.testing.expect(m.hasNpu());
    try std.testing.expectEqual(cpuid.cpu0, m.primary().cpuid);
    try std.testing.expectEqual(cpuid.cpu1, m.core(.cpu1).?.cpuid);
}

test "vendor.renesas.ra8p1 limits match HUM R01UH1064EJ0130 and part geometry" {
    const lim = ra8p1.limits;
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
    try std.testing.expectEqual(memmap.sdram_end - memmap.sdram_base, lim.sdram_bytes);
}
