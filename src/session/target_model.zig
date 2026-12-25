//! Pure-Zig target model re-exported from ra8_target_model (RA8EMU-1372, RA8FW-1934).
const std = @import("std");

const session_root = @import("root.zig");
const target_model = @import("ra8_target_model");
const test_ra8_chip = @import("ra8_chip");

/// Underlying leaf package module for downstream comptime diamond guards.
pub const raw = target_model;

pub const board = target_model.board;
pub const bus = target_model.bus;
pub const device = target_model.device;
pub const seam_symbols = target_model.seam_symbols;
pub const sysc = target_model.sysc;

const tm = target_model;

const chip_memmap = test_ra8_chip.core.memmap;
const chip_part = test_ra8_chip.core.part;
const periph = test_ra8_chip.periph;
const session = session_root;

test "chip memmap bases and sizes match ra8_target_model" {
    try std.testing.expectEqual(tm.device.mem.itcm_base, chip_memmap.itcm_base);
    try std.testing.expectEqual(tm.device.mem.itcm_size, chip_memmap.itcm_end - chip_memmap.itcm_base);
    try std.testing.expectEqual(tm.device.mem.mram_base, chip_memmap.mram_base);
    try std.testing.expectEqual(tm.device.mem.mram_size, chip_memmap.mram_end - chip_memmap.mram_base);
    try std.testing.expectEqual(tm.device.mem.dtcm_base, chip_memmap.dtcm_base);
    try std.testing.expectEqual(tm.device.mem.dtcm_size, chip_memmap.dtcm_end - chip_memmap.dtcm_base);
    try std.testing.expectEqual(tm.device.mem.sram_base, chip_memmap.sram_base);
    try std.testing.expectEqual(tm.device.mem.sram_size, chip_memmap.sram_end - chip_memmap.sram_base);
    try std.testing.expectEqual(tm.device.mem.sdram_base, chip_memmap.sdram_base);
    try std.testing.expectEqual(tm.board.ek_ra8d2.sdram.size, chip_memmap.sdram_end - chip_memmap.sdram_base);
    try std.testing.expectEqual(tm.board.ra8p1.sdram.size, chip_memmap.sdram_end - chip_memmap.sdram_base);
    try std.testing.expectEqual(tm.bus.idau_ns_alias_offset, chip_memmap.ns_offset);
    try std.testing.expectEqual(tm.bus.core_ppb_base, chip_memmap.ppb_base);
}

test "chip part geometry matches ra8_target_model device capacities" {
    const cap = tm.device.capacity;
    inline for (.{ chip_part.Part.ra8d2, chip_part.Part.ra8p1 }) |part| {
        const geom = chip_part.map.of(part);
        try std.testing.expectEqual(tm.device.mem.mram_base, geom.mram_base);
        try std.testing.expectEqual(cap.mram_bytes, geom.mram_bytes);
        try std.testing.expectEqual(tm.device.mem.sram_base, geom.sram_base);
        try std.testing.expectEqual(cap.user_sram_bytes, geom.sram_bytes);
        try std.testing.expectEqual(cap.m85_itcm_bytes, geom.cpu0_tcm_bank_bytes);
        try std.testing.expectEqual(cap.m85_icache_bytes, geom.cpu0_cache_bank_bytes);
        try std.testing.expectEqual(cap.m33_ctcm_bytes, geom.cpu1_tcm_bank_bytes);
        try std.testing.expectEqual(cap.m33_ccache_bytes, geom.cpu1_cache_bank_bytes);
    }
}

test "chip peripheral and security bases match ra8_target_model bus and sysc" {
    try std.testing.expectEqual(tm.bus.periph_base, periph.registry.base);
    try std.testing.expectEqual(tm.bus.idau_ns_alias_offset, periph.registry.ns_offset);
    try std.testing.expectEqual(tm.bus.periph_ns_base, periph.registry.ns_base);
    try std.testing.expectEqual(tm.bus.cpscu_base, periph.cpscu.sram.cpscu_base);
    try std.testing.expectEqual(tm.bus.pscu_base, periph.pscu.win_base);
    try std.testing.expectEqual(tm.bus.samon_cms, periph.pscu.samon.cms_address);
    try std.testing.expectEqual(tm.bus.samon_sfs, periph.pscu.samon.sfs_address);
    try std.testing.expectEqual(tm.sysc.prcr, periph.prcr.win_base);
    try std.testing.expectEqual(tm.sysc.sosccr, periph.subclock.win_base);
    try std.testing.expectEqual(tm.sysc.lococr, periph.subclock.loco.address);
    try std.testing.expectEqual(tm.sysc.pllcr, periph.oscsf.win_base);
    try std.testing.expectEqual(tm.sysc.oscsf, periph.oscsf.win_base + periph.oscsf.regs.oscsf);
    try std.testing.expectEqual(tm.sysc.syrstmsk0, periph.syrstmsk.win_base);
}

test "chip core PPB and SCS alias bases match ra8_target_model bus" {
    try std.testing.expectEqual(tm.bus.core_itm_base, periph.itm.base);
    try std.testing.expectEqual(tm.bus.core_dwt_base, periph.dwt.base);
    try std.testing.expectEqual(tm.bus.core_fpb_base, periph.fpb.base);
    try std.testing.expectEqual(tm.bus.core_scs_base, periph.scs_alias.scs.first);
    try std.testing.expectEqual(tm.bus.core_itns_base, periph.scs_alias.itns.first);
    try std.testing.expectEqual(tm.bus.core_scb_base, periph.scs_alias.scb.first);
    try std.testing.expectEqual(tm.bus.core_scb_base, periph.cpuid.address);
    try std.testing.expectEqual(tm.bus.core_dcb_base, periph.dcb.base);
    try std.testing.expectEqual(tm.bus.core_scs_ns_base, periph.scs_alias.scs_ns.first);
    try std.testing.expectEqual(tm.bus.core_scb_ns_base, periph.scs_alias.scb_ns.first);
}

test "session seam symbols and re-export match ra8_target_model" {
    try std.testing.expectEqual(tm.device.mem.mram_base, session.boot_slots.layout.mram_base);
    try std.testing.expectEqualStrings(tm.seam_symbols.dfu_trigger, session.boot_slots.layout.trigger_symbol);
    try std.testing.expectEqualStrings(tm.seam_symbols.tx_thread_current_ptr, session.rtos.hook.symbol);
    try std.testing.expectEqualStrings(tm.seam_symbols.txm_loaded_list_ptr, session.rtos_modules.modules.list_symbol);
    try std.testing.expectEqualStrings(tm.seam_symbols.txm_memory_fault_info, session.rtos_modules.publish.fault_symbol);
    try std.testing.expectEqualStrings(tm.seam_symbols.widget_debug_tree, session.widget_tree.symbol);
    try std.testing.expectEqualStrings(tm.seam_symbols.reset_handler, session.target_model.seam_symbols.reset_handler);
}

test "vendor ra8p1 limits match ra8_target_model device capacities and board map" {
    const lim = test_ra8_chip.vendor.renesas.ra8p1.limits;
    const cap = tm.device.capacity;
    const b = tm.board.ra8p1;
    try std.testing.expectEqual(cap.mram_bytes, lim.mram_bytes);
    try std.testing.expectEqual(cap.user_sram_bytes, lim.user_sram_bytes);
    try std.testing.expectEqual(cap.sram_island_bytes, lim.sram_island_bytes);
    try std.testing.expectEqual(cap.m85_itcm_bytes, lim.m85_itcm_bytes);
    try std.testing.expectEqual(cap.m85_dtcm_bytes, lim.m85_dtcm_bytes);
    try std.testing.expectEqual(cap.m85_icache_bytes, lim.m85_icache_bytes);
    try std.testing.expectEqual(cap.m85_dcache_bytes, lim.m85_dcache_bytes);
    try std.testing.expectEqual(cap.m33_ctcm_bytes, lim.m33_ctcm_bytes);
    try std.testing.expectEqual(cap.m33_stcm_bytes, lim.m33_stcm_bytes);
    try std.testing.expectEqual(cap.m33_ccache_bytes, lim.m33_ccache_bytes);
    try std.testing.expectEqual(cap.m33_scache_bytes, lim.m33_scache_bytes);
    try std.testing.expectEqual(tm.device.mem.itcm_size, lim.m85_tcm_floor_bytes);
    try std.testing.expectEqual(b.sram.size, lim.sram0_bytes);
    try std.testing.expectEqual(b.noinit.size, lim.noinit_bytes);
    try std.testing.expectEqual(b.ns_sram.size, lim.ns_sram_bytes);
    try std.testing.expectEqual(b.sdram.size, lim.sdram_bytes);
}
