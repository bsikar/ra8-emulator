//! Tests for src/chip/core/part/map.zig: each part's geometry against its
//! datasheet row, and against what src/chip/core/memmap.zig maps.

const std = @import("std");
const ra8 = @import("ra8");
const memmap = ra8.chip.core.memmap;
const part_map = ra8.chip.core.part.map;

fn expectDualCoreRow(geometry: part_map.Geometry) !void {
    try std.testing.expectEqual(@as(u32, 1024 * 1024), geometry.mram_bytes);
    try std.testing.expectEqual(@as(u32, 1664 * 1024), geometry.sram_bytes);
    try std.testing.expectEqual(@as(u32, 2048 * 1024), geometry.sramIslandBytes());
    try std.testing.expectEqual(@as(u32, 256 * 1024), geometry.cpu0TcmBytes());
    try std.testing.expectEqual(@as(u32, 64 * 1024), geometry.cpu0_tcm_floor_bytes);
    try std.testing.expectEqual(@as(u32, 128 * 1024), geometry.cpu1TcmBytes());
    try std.testing.expectEqual(@as(u32, 32 * 1024), geometry.cpu0CacheBytes());
    try std.testing.expectEqual(@as(u32, 32 * 1024), geometry.cpu1CacheBytes());
    try std.testing.expect(!geometry.cpu1_cache_reset_enabled);
}

test "the RA8D2 matches its datasheet's dual-core row" {
    const geometry = part_map.of(.ra8d2);
    try expectDualCoreRow(geometry);
    try std.testing.expect(std.mem.indexOf(u8, geometry.source, "Table 1.14") != null);
}

test "the RA8P1 matches its datasheet and HUM R01UH1064EJ0130 citations" {
    const geometry = part_map.of(.ra8p1);
    try expectDualCoreRow(geometry);
    try std.testing.expect(std.mem.indexOf(u8, geometry.source, "Table 1.15") != null);
    try std.testing.expect(std.mem.indexOf(u8, geometry.source, "R01UH1064EJ0130") != null);
    try std.testing.expect(std.mem.indexOf(u8, geometry.source, "Sec 2.1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, geometry.source, "Table 2.34") != null);
    try std.testing.expect(std.mem.indexOf(u8, geometry.source, "split from RA8D2") == null);
}

test "the mapped SRAM is exactly the part's SRAM on both parts" {
    for ([_]ra8.chip.core.part.Part{ .ra8d2, .ra8p1 }) |part| {
        const geometry = part_map.of(part);
        try std.testing.expectEqual(memmap.sram_base, geometry.sram_base);
        try std.testing.expectEqual(memmap.sram_end - memmap.sram_base, geometry.sram_bytes);
    }
}

test "the M85 DTCM window mapped today matches the 64 KiB ECC floor inside the 128 KiB bank" {
    const geometry = part_map.of(.ra8p1);
    const mapped_dtcm = memmap.dtcm_end - memmap.dtcm_base;
    try std.testing.expectEqual(geometry.cpu0_tcm_floor_bytes, mapped_dtcm);
    try std.testing.expect(mapped_dtcm < geometry.cpu0_tcm_bank_bytes);
}
