//! Cross-chip target-model parity contract tests verifying `RA8D2`, `RA8P1`,
//! `RA8E1`, and `RA4T1` memory layouts, peripheral windows, sparse SCI channel
//! inventories, MSTP defaults, and `RA4T1` `ACMPHS0..2` (`R01UH0999EJ0140`)
//! against `bsikar/ra8-target-model` (`RA8EMU-1769`).
const std = @import("std");
const ra8 = @import("ra8");
const tm = @import("ra8_target_model");

const Board = ra8.board.board.Board;
const catalog = ra8.chip.core.machine.catalog;
const cpu0_store = ra8.board.cpu0_store;
const memmap = ra8.chip.core.memmap;
const periph = ra8.chip.periph;
const ra4t1 = ra8.chip.vendor.renesas.ra4t1;
const ra8e1 = ra8.chip.vendor.renesas.ra8e1;
const ra8p1 = ra8.chip.vendor.renesas.ra8p1;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;

fn findRegion(regions: []const ra8.chip.core.machine.memory.Region, name: []const u8) !ra8.chip.core.machine.memory.Region {
    for (regions) |reg| {
        if (std.mem.eql(u8, reg.name, name)) return reg;
    }
    return error.RegionNotFound;
}

test "cross-chip target-model memory maps match RA8D2, RA8P1, RA8E1, and RA4T1" {
    // RA8D2 & RA8P1 dual-core MRAM / SRAM / DTCM / SDRAM geometry.
    const cap = tm.device.capacity;
    const d2_sram = try findRegion(catalog.ra8d2.memory.regions, "SRAM");
    const d2_mram = try findRegion(catalog.ra8d2.memory.regions, "MRAM");
    const d2_dtcm = try findRegion(catalog.ra8d2.memory.regions, "DTCM");
    const d2_sdram = try findRegion(catalog.ra8d2.memory.regions, "SDRAM");
    try std.testing.expectEqual(tm.device.mem.mram_base, d2_mram.base);
    try std.testing.expectEqual(cap.mram_bytes, d2_mram.size);
    try std.testing.expectEqual(tm.device.mem.sram_base, d2_sram.base);
    try std.testing.expectEqual(cap.user_sram_bytes, d2_sram.size);
    try std.testing.expectEqual(tm.device.mem.dtcm_base, d2_dtcm.base);
    try std.testing.expectEqual(tm.device.mem.sdram_base, d2_sdram.base);
    try std.testing.expectEqual(cap.mram_bytes, ra8p1.limits.mram_bytes);
    try std.testing.expectEqual(cap.user_sram_bytes, ra8p1.limits.user_sram_bytes);

    // RA8E1 single-core Flash, Data Flash, SRAM1, ITCM, DTCM, Standby SRAM.
    const e1_map = tm.board.SingleCoreBoardMemmap.fromDeviceId(.ra8e1).?;
    const e1_flash = try findRegion(catalog.ra8e1.memory.regions, "FLASH");
    const e1_sram = try findRegion(catalog.ra8e1.memory.regions, "SRAM1");
    const e1_itcm = try findRegion(catalog.ra8e1.memory.regions, "ITCM");
    const e1_dtcm = try findRegion(catalog.ra8e1.memory.regions, "DTCM");
    const e1_standby = try findRegion(catalog.ra8e1.memory.regions, "STANDBY_SRAM");
    const e1_dflash = try findRegion(catalog.ra8e1.memory.regions, "DATA_FLASH");
    try std.testing.expectEqual(e1_map.code_flash.base, e1_flash.base);
    try std.testing.expectEqual(e1_map.code_flash.size, e1_flash.size);
    try std.testing.expectEqual(e1_map.sram.base, e1_sram.base);
    try std.testing.expectEqual(e1_map.sram.size, e1_sram.size);
    try std.testing.expectEqual(e1_map.itcm.?.base, e1_itcm.base);
    try std.testing.expectEqual(e1_map.itcm.?.size, e1_itcm.size);
    try std.testing.expectEqual(e1_map.dtcm.?.base, e1_dtcm.base);
    try std.testing.expectEqual(e1_map.dtcm.?.size, e1_dtcm.size);
    try std.testing.expectEqual(e1_map.standby_sram.?.base, e1_standby.base);
    try std.testing.expectEqual(e1_map.standby_sram.?.size, e1_standby.size);
    try std.testing.expectEqual(e1_map.data_flash.base, e1_dflash.base);
    try std.testing.expectEqual(e1_map.data_flash.size, e1_dflash.size);

    // RA4T1 single-core Flash, Data Flash, SRAM0 (40 KiB @ 0x2000_0000).
    const t1_map = tm.board.SingleCoreBoardMemmap.fromDeviceId(.ra4t1).?;
    const t1_flash = try findRegion(catalog.ra4t1.memory.regions, "Code Flash");
    const t1_dflash = try findRegion(catalog.ra4t1.memory.regions, "Data Flash");
    const t1_sram = try findRegion(catalog.ra4t1.memory.regions, "SRAM0");
    try std.testing.expectEqual(t1_map.code_flash.base, t1_flash.base);
    try std.testing.expectEqual(t1_map.code_flash.size, t1_flash.size);
    try std.testing.expectEqual(t1_map.data_flash.base, t1_dflash.base);
    try std.testing.expectEqual(t1_map.data_flash.size, t1_dflash.size);
    try std.testing.expectEqual(t1_map.sram.base, t1_sram.base);
    try std.testing.expectEqual(t1_map.sram.size, t1_sram.size);
}

test "cross-chip target-model bus, peripheral windows, and sparse SCI bases match emulator" {
    // Shared RA8D2/RA8P1 peripheral bases.
    const b8 = tm.bus.forDevice(.ra8d2);
    try std.testing.expectEqual(b8.mstp_base, periph.mstp.win_base);
    try std.testing.expectEqual(b8.pscu_base, periph.pscu.win_base);
    try std.testing.expectEqual(b8.core_ppb_base, memmap.ppb_base);
    try std.testing.expectEqual(b8.core_scb_base, periph.scs_alias.scb.first);

    try std.testing.expectEqual(tm.periph.ra8.sci.base, periph.sci.win_base);
    try std.testing.expectEqual(tm.periph.ra8.spi.base, periph.spi.win_base);
    try std.testing.expectEqual(tm.periph.ra8.riic.base, periph.riic.win_base);
    try std.testing.expectEqual(tm.periph.ra8.i3c.base, periph.i3c.win_base);
    try std.testing.expectEqual(tm.periph.ra8.agt.base, periph.agt.win_base);
    try std.testing.expectEqual(tm.periph.ra8.ulpt.base, periph.ulpt.win_base);
    try std.testing.expectEqual(tm.periph.ra8.gpt.base, periph.gpt.win_base);
    try std.testing.expectEqual(tm.periph.ra8.poeg.base, periph.poeg.win_base);
    try std.testing.expectEqual(tm.periph.ra8.dac.base, periph.dac.win_base);
    try std.testing.expectEqual(tm.periph.ra8.acmphs.base, periph.acmphs.win_base);
    try std.testing.expectEqual(tm.periph.ra8.ssie.base, periph.ssie.win_base);
    try std.testing.expectEqual(tm.periph.ra8.sdhi.base, periph.sdhi.win_base);
    try std.testing.expectEqual(tm.periph.ra8.cac.base, periph.cac.win_base);
    try std.testing.expectEqual(tm.periph.ra8.crc.base, periph.crc.win_base);
    try std.testing.expectEqual(tm.periph.ra8.doc.base, periph.doc.win_base);
    try std.testing.expectEqual(tm.periph.ra8.elc.base, periph.elc.win_base);
    try std.testing.expectEqual(tm.periph.ra8.ceu.base, periph.ceu.win_base);
    try std.testing.expectEqual(tm.periph.ra8.pdm.base, periph.pdm.win_base);
    try std.testing.expectEqual(tm.periph.ra8.glcdc.base, periph.glcdc.win_base);
    try std.testing.expectEqual(tm.periph.ra8.drw.base, periph.drw.win_base);
    try std.testing.expectEqual(tm.periph.ra8.rsip.base, periph.rsip.win_base);
    try std.testing.expectEqual(tm.periph.ra8p1.npu.base, periph.npu.win_base);

    // RA8E1 bus & MSTP reset parity.
    const be1 = tm.bus.forDevice(.ra8e1);
    try std.testing.expectEqual(be1.mstp_base, periph.mstp.win_base);
    try std.testing.expectEqual(be1.pscu_base, periph.pscu.win_base);
    var e1_mstp: periph.mstp.Mstp = .{};
    e1_mstp.resetRa8e1();
    try std.testing.expectEqual(tm.periph.ra8e1.mstp_reset_a, e1_mstp.regs[0]);
    try std.testing.expectEqual(tm.periph.ra8e1.mstp_reset_rest, e1_mstp.regs[1]);
    try std.testing.expectEqual(tm.periph.ra8e1.mstp_reset_rest, e1_mstp.regs[2]);
    try std.testing.expectEqual(tm.periph.ra8e1.mstp_reset_rest, e1_mstp.regs[3]);
    try std.testing.expectEqual(tm.periph.ra8e1.mstp_reset_rest, e1_mstp.regs[4]);
    // Sparse SCI channel mask on RA8E1 (SCI0..4, SCI9).
    try std.testing.expectEqual(@as(u16, 0x021F), tm.periph.ra8e1.sci_channel_mask);
    _ = ra8e1;

    // RA4T1 bus, peripheral windows, sparse SCI (0, 9), and MSTP reset defaults.
    const bt1 = tm.bus.forDevice(.ra4t1);
    try std.testing.expectEqual(bt1.mstp_base, ra4t1.mstp.win_base);
    try std.testing.expectEqual(bt1.pscu_base, ra4t1.pscu.win_base);
    try std.testing.expectEqual(bt1.icu_base, ra4t1.icu.win_base);
    try std.testing.expect(bt1.periph_ns_base == null);

    var t1_mstp = ra4t1.mstp.Mstp.init();
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_reset_a, t1_mstp.read(ra4t1.mstp.win_base + ra4t1.mstp.ofs.a, 4));
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_reset_rest, t1_mstp.read(ra4t1.mstp.win_base + ra4t1.mstp.ofs.b, 4));
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_reset_rest, t1_mstp.read(ra4t1.mstp.win_base + ra4t1.mstp.ofs.c, 4));
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_reset_rest, t1_mstp.read(ra4t1.mstp.win_base + ra4t1.mstp.ofs.d, 4));
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_reset_rest, t1_mstp.read(ra4t1.mstp.win_base + ra4t1.mstp.ofs.e, 4));

    try std.testing.expectEqual(tm.periph.ra4t1.sci0.base, ra4t1.sci.base0);
    try std.testing.expectEqual(tm.periph.ra4t1.sci9.base, ra4t1.sci.base9);
    try std.testing.expectEqual(tm.periph.ra4t1.agt.base, ra4t1.timers.agt_base);
    try std.testing.expectEqual(tm.periph.ra4t1.gpt.base, ra4t1.gpt.win_base);
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_i3c0.mask(), ra4t1.mstp.bit.i3c0);
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_spi0.mask(), ra4t1.mstp.bit.spi0);
    try std.testing.expectEqual(tm.periph.ra4t1.mstp_spi1.mask(), ra4t1.mstp.bit.spi1);
}

test "RA4T1 ACMPHS0..2 matches R01UH0999EJ0140 silicon map and MSTPD28..26 gating" {
    // R01UH0999EJ0140: RA4T1 integrates 3 ACMPHS channels (ACMPHS0..2) at
    // 0x400F_4000, 0x400F_4100, and 0x400F_4200, gated by MSTPD28..26.
    try std.testing.expectEqual(@as(u32, 0x400F_4000), ra4t1.periph_base.acmphs0_addr);
    try std.testing.expectEqual(@as(u32, 1 << 28), ra4t1.mstp.bit.acmphs0);
    try std.testing.expectEqual(@as(u32, 1 << 27), ra4t1.mstp.bit.acmphs1);
    try std.testing.expectEqual(@as(u32, 1 << 26), ra4t1.mstp.bit.acmphs2);

    // Assert 100% lockstep with ra8-target-model v0.1.4 (RA4T1 ACMPHS0..2).
    try std.testing.expectEqual(@as(u8, 3), tm.periph.forDevice(.ra4t1).counts.acmphs);
    try std.testing.expectEqual(tm.periph.ra4t1.acmphs.base, ra4t1.periph_base.acmphs0_addr);
    try std.testing.expectEqual(@as(u8, 3), tm.periph.ra4t1.acmphs.count);
    try std.testing.expectEqual(tm.periph.ra4t1.acmphs.mstp[0].mask(), ra4t1.mstp.bit.acmphs0);
    try std.testing.expectEqual(tm.periph.ra4t1.acmphs.mstp[1].mask(), ra4t1.mstp.bit.acmphs1);
    try std.testing.expectEqual(tm.periph.ra4t1.acmphs.mstp[2].mask(), ra4t1.mstp.bit.acmphs2);

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.ra4t1;

    var store: cpu0_store.Cpu0 = .{};
    defer store.close();
    store.store = try Store.initFor(null, catalog.ra4t1.memory);
    try wiring.attachBlocks(board, store.own());

    // All three ACMPHS channels start clock-gated; writes are ignored until ungated.
    for (0..3) |ch| {
        const addr = ra4t1.periph_base.acmphs0_addr + @as(u32, @intCast(ch)) * periph.acmphs.stride;
        board.bus.write(addr + periph.acmphs.off.cmpctl, 1, 0x80);
        try std.testing.expectEqual(@as(u32, 0), board.bus.read(addr + periph.acmphs.off.cmpctl, 1));
    }

    // Ungate ACMPHS0..2 in MSTPCRD and verify each channel accepts CMPCTL.
    const acmp_mask = ra4t1.mstp.bit.acmphs0 | ra4t1.mstp.bit.acmphs1 | ra4t1.mstp.bit.acmphs2;
    board.bus.write(ra4t1.mstp.win_base + ra4t1.mstp.ofs.d, 4, ~acmp_mask);
    for (0..3) |ch| {
        const addr = ra4t1.periph_base.acmphs0_addr + @as(u32, @intCast(ch)) * periph.acmphs.stride;
        board.bus.write(addr + periph.acmphs.off.cmpctl, 1, 0x80);
        try std.testing.expectEqual(@as(u32, 0x80), board.bus.read(addr + periph.acmphs.off.cmpctl, 1));
    }
}
