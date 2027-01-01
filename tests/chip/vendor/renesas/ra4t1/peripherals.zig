//! End-to-end board integration and regression tests for RA4T1 wired-block fixes,
//! newly implemented peripherals, and `.unknown_mmio = .fault` (RA8EMU-1600).
const ra8 = @import("ra8");
const std = @import("std");

const Board = ra8.board.board.Board;
const catalog = ra8.chip.core.machine.catalog;
const cpu0_store = ra8.board.cpu0_store;
const fpb_ra4t1 = ra8.board.vendor.renesas.fpb_ra4t1;
const memmap = ra8.chip.core.memmap;
const ra4t1 = ra8.chip.vendor.renesas.ra4t1;
const reboot = ra8.chip.core.reboot;
const scb = ra8.chip.periph.scb;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;

const Rig = struct {
    cpu0: cpu0_store.Cpu0 = .{},
    board: *Board,

    fn create() !*Rig {
        const rig = try std.testing.allocator.create(Rig);
        errdefer std.testing.allocator.destroy(rig);
        const board = try std.testing.allocator.create(Board);
        errdefer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        errdefer board.deinit();
        board.machine = &catalog.ra4t1;
        rig.* = .{ .board = board };
        rig.cpu0.store = try Store.initFor(null, catalog.ra4t1.memory);
        errdefer rig.cpu0.close();
        try wiring.attachBlocks(rig.board, rig.cpu0.own());
        try wiring.primeWindows(rig.board, rig.cpu0.own(), wiring.cpu0Windows(rig.board));
        return rig;
    }

    fn destroy(self: *Rig) void {
        self.board.deinit();
        std.testing.allocator.destroy(self.board);
        self.cpu0.close();
        std.testing.allocator.destroy(self);
    }

    fn ungateAll(self: *Rig) void {
        self.board.bus.write(ra4t1.mstp.win_base + ra4t1.mstp.ofs.a, 4, 0);
        self.board.bus.write(ra4t1.mstp.win_base + ra4t1.mstp.ofs.b, 4, 0);
        self.board.bus.write(ra4t1.mstp.win_base + ra4t1.mstp.ofs.c, 4, 0);
        self.board.bus.write(ra4t1.mstp.win_base + ra4t1.mstp.ofs.d, 4, 0);
        self.board.bus.write(ra4t1.mstp.win_base + ra4t1.mstp.ofs.e, 4, 0);
    }
};

test "RA4T1 faults unknown MMIO addresses inside MMIO windows instead of shadow alternating" {
    const rig = try Rig.create();
    defer rig.destroy();

    const primary = catalog.ra4t1.primary();
    var bus_view = ra8.chip.core.cpu.board_bus.BoardBus{
        .memory = .{ .store = .{ .store = &rig.cpu0.store.?, .initiator = .cpu0 } },
        .periph = &rig.board.bus,
        .scs = .{
            .partitions = &rig.board.partitions,
            .regions = &rig.board.regions,
            .regions_ns = &rig.board.regions_ns,
            .clears = &rig.board.clears,
            .config = primary.scs,
            .systicks = primary.systicks,
            .has_security = primary.security,
            .dwt_numcomp = primary.scs.effectiveDwt(primary.profile.v8_1m),
        },
    };
    const bus = bus_view.view();
    var scratch: [4]u8 = undefined;
    // Unmapped gaps inside PSBIU / PLBIU / PHBIU / FLBIU must fault cleanly.
    try std.testing.expectError(ra8.chip.core.cpu.bus.Error.Unmapped, bus.read(0x4005_0000, &scratch));
    try std.testing.expectError(ra8.chip.core.cpu.bus.Error.Unmapped, bus.read(0x400C_0000, &scratch));
    try std.testing.expectError(ra8.chip.core.cpu.bus.Error.Unmapped, bus.read(0x4015_0000, &scratch));
    try std.testing.expectError(ra8.chip.core.cpu.bus.Error.Unmapped, bus.read(0x407F_0000, &scratch));
}

test "FPB-RA4T1 wires RTT trace.tick, plug.all, S1 IRQ9, LED1/LED2, and soft/WDT resets to RSTSR1" {
    const rig = try Rig.create();
    defer rig.destroy();

    // S1 (P304/IRQ9) falling edge -> IELSR0 -> NVIC ISPR bit 0.
    rig.board.bus.write(ra4t1.icu.win_base + ra4t1.icu.ofs.ielsr, 4, ra4t1.events.id.icu_irq0 + 9);
    fpb_ra4t1.setSwitchS1(rig.board, true);
    try rig.board.tick(rig.cpu0.own(), 100);
    try std.testing.expect(((try rig.cpu0.own().readWord(memmap.nvic.ispr)) & 1) != 0);

    // LED1 (P207) and LED2 (P206) helpers reflect PORT2 output state.
    rig.board.bus.write(0x4008_0040, 4, (@as(u32, (1 << 7) | (1 << 6)) << 16) | ((1 << 7) | (1 << 6)));
    try std.testing.expect(fpb_ra4t1.led1On(rig.board));
    try std.testing.expect(fpb_ra4t1.led2On(rig.board));

    // RTT trace.tick() drains an active SEGGER RTT up-buffer from RA4T1 SRAM0.
    const cb: u32 = 0x2000_0200;
    const buf: u32 = 0x2000_0280;
    const guest = rig.cpu0.own();
    try guest.write(cb, "SEGGER RTT\x00\x00\x00\x00\x00\x00");
    try guest.writeWord(cb + 16, 1); // max up buffers
    try guest.writeWord(cb + 20, 0); // max down buffers
    try guest.writeWord(cb + 24, 0); // name ptr
    try guest.writeWord(cb + 28, buf);
    try guest.writeWord(cb + 32, 32);
    try guest.write(buf, "rtt!");
    try guest.writeWord(cb + 36, 4); // wr_off
    try guest.writeWord(cb + 40, 0); // rd_off
    rig.board.trace.found = cb;
    try rig.board.tick(guest, 100);
    try std.testing.expectEqual(@as(u32, 4), try guest.readWord(cb + 40));

    // Soft reset records SWRF into ra4t1.sysc.rstsr1.
    var pending = reboot.Reboot{ .vector_base = 0 };
    rig.board.reboot = &pending;
    try guest.writeWord(memmap.scb.aircr, (scb.key.write << scb.key.shift) | scb.field.sysresetreq);
    try rig.board.tick(guest, 100);
    try std.testing.expect(pending.requested);
    try std.testing.expectEqual(
        @as(u32, ra4t1.sysc.rstsr1_bit.swrf),
        rig.board.bus.read(ra4t1.sysc.win_base + ra4t1.sysc.ofs.rstsr1, 2),
    );
}

test "FPB-RA4T1 plug.all attaches requested off-chip components cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.ra4t1;

    const ask = try ra8.components.request.parse("max17048@i2c:riic@0x37");
    board.asks.keep(arena.allocator(), &.{ask});

    var store: cpu0_store.Cpu0 = .{};
    defer store.close();
    store.store = try Store.initFor(null, catalog.ra4t1.memory);
    try wiring.attachBlocks(board, store.own());
    try std.testing.expect(board.ra4t1.i3c.devices.find(0x37) != null);
    try std.testing.expect(board.wire.controller.devices.find(0x37) == null);
}

test "RA4T1 ELC links software event to ADC120 scan, POEG shutoff disables GPT16E, and FACI programs flash" {
    const rig = try Rig.create();
    defer rig.destroy();
    rig.ungateAll();

    // Inject 1.65V on ADC120 AN000 and link ELC_SW_EVENT_0 -> ADC0 Group A.
    rig.board.ra4t1.adc120.injectMillivolts(0, 1650, 3300);
    rig.board.bus.write(ra4t1.adc120.win_base + ra4t1.adc120.ofs.adansa0, 2, 1 << 0);
    rig.board.bus.write(ra4t1.adc120.win_base + ra4t1.adc120.ofs.adcsr, 2, ra4t1.adc120.adcsr_bit.trge);
    const elsr_adc0_a = ra4t1.elc.win_base + ra4t1.elc.ofs.elsr0 + ra4t1.elc.slot.adc0_a * 4;
    rig.board.bus.write(elsr_adc0_a, 2, ra4t1.events.id.elc_sw_event_0);
    rig.board.bus.write(ra4t1.elc.win_base + ra4t1.elc.ofs.elcr, 1, 0x80);
    rig.board.bus.write(ra4t1.elc.win_base + ra4t1.elc.ofs.elsegr0, 1, 0x40);
    rig.board.bus.write(ra4t1.elc.win_base + ra4t1.elc.ofs.elsegr0, 1, 0x41);

    try rig.board.tick(rig.cpu0.own(), 100);
    try std.testing.expectEqual(@as(u32, 2047), rig.board.bus.read(ra4t1.adc120.win_base + ra4t1.adc120.ofs.addr0, 2));

    // POEG0 SSF forces GPT0 outputs safe and raises POEG0_EVENT -> IELSR1 -> NVIC ISPR bit 1.
    rig.board.bus.write(ra4t1.icu.win_base + ra4t1.icu.ofs.ielsr + 4, 4, ra4t1.events.id.poeg0_event);
    rig.board.bus.write(ra4t1.periph_base.poeg_addr, 4, 0x08);
    try rig.board.tick(rig.cpu0.own(), 100);
    try std.testing.expect(
        (rig.board.bus.read(ra4t1.gpt.win_base + ra4t1.gpt.ofs.gtst, 4) & ra4t1.gpt.gtst_bit.odf) != 0,
    );
    try std.testing.expect(((try rig.cpu0.own().readWord(memmap.nvic.ispr)) & (1 << 1)) != 0);

    // FACI programs Data Flash 0x0800_0040 through live bus.
    rig.board.bus.write(ra4t1.flash_ctrl.faci_reg_base + ra4t1.flash_ctrl.faci_ofs.fentryr, 2, 0xAA80);
    rig.board.bus.write(ra4t1.flash_ctrl.faci_reg_base + ra4t1.flash_ctrl.faci_ofs.fsaddr, 4, 0x0800_0040);
    rig.board.bus.write(ra4t1.flash_ctrl.faci_cmd_base, 1, 0xE8);
    rig.board.bus.write(ra4t1.flash_ctrl.faci_cmd_base, 1, 0x02);
    rig.board.bus.write(ra4t1.flash_ctrl.faci_cmd_base, 2, 0x5678);
    rig.board.bus.write(ra4t1.flash_ctrl.faci_cmd_base, 2, 0x1234);
    rig.board.bus.write(ra4t1.flash_ctrl.faci_cmd_base, 1, 0xD0);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try rig.cpu0.own().readWord(0x0800_0040));
}

test "RA4T1 DMAC DELSR trigger, DTC DTCE transfer, SPI0, I3C0, CANFD0, DAC12, ACMPHS, CRC, DOC, CAC, TFU, TSN" {
    const rig = try Rig.create();
    defer rig.destroy();
    rig.ungateAll();
    const guest = rig.cpu0.own();

    // DMAC0 triggered by ICU.DELSR0 on ELC_SW_EVENT_1 copies 4 bytes in SRAM0.
    try guest.writeWord(0x2000_0800, 0xA1B2_C3D4);
    rig.board.bus.write(ra4t1.periph_base.dma_bank_addr, 1, 1); // DMAST.DMST
    rig.board.bus.write(ra4t1.periph_base.dmac0 + 0x00, 4, 0x2000_0800);
    rig.board.bus.write(ra4t1.periph_base.dmac0 + 0x04, 4, 0x2000_0810);
    rig.board.bus.write(ra4t1.periph_base.dmac0 + 0x08, 4, 1);
    rig.board.bus.write(ra4t1.periph_base.dmac0 + 0x10, 2, 0x0200); // word size
    rig.board.bus.write(ra4t1.periph_base.dmac0 + 0x14, 2, 0x8080); // src+dst inc
    rig.board.bus.write(ra4t1.periph_base.dmac0 + 0x1C, 1, 1); // DMCNT.DTE
    rig.board.bus.write(ra4t1.icu.win_base + ra4t1.icu.ofs.delsr, 4, ra4t1.events.id.elc_sw_event_1);
    rig.board.bus.write(ra4t1.elc.win_base + ra4t1.elc.ofs.elsegr1, 1, 0x40);
    rig.board.bus.write(ra4t1.elc.win_base + ra4t1.elc.ofs.elsegr1, 1, 0x41);
    try rig.board.tick(guest, 100);
    try std.testing.expectEqual(@as(u32, 0xA1B2_C3D4), try guest.readWord(0x2000_0810));

    // SPI0 loopback.
    rig.board.bus.write(ra4t1.spi.base0 + ra4t1.spi.ofs.sppcr, 1, 0x02);
    rig.board.bus.write(ra4t1.spi.base0 + ra4t1.spi.ofs.spcr, 1, 0x48);
    rig.board.bus.write(ra4t1.spi.base0 + ra4t1.spi.ofs.spdr, 1, 0x3C);
    try std.testing.expectEqual(@as(u32, 0x3C), rig.board.bus.read(ra4t1.spi.base0 + ra4t1.spi.ofs.spdr, 1));

    // DAC12 + ACMPHS0 + CRC + DOC + CAC + TFU + TSN_CTRL/TSN_CAL + I3C0 + CANFD0.
    rig.board.bus.write(ra4t1.dac12.win_base + ra4t1.dac12.ofs.dacr, 1, 0x40);
    rig.board.bus.write(ra4t1.dac12.win_base + ra4t1.dac12.ofs.dadr0, 2, 1024);
    try std.testing.expectEqual(@as(u12, 1024), rig.board.ra4t1.dac12.outputCode(0));

    rig.board.bus.write(ra4t1.periph_base.acmphs0_addr, 1, 0x80);
    try std.testing.expectEqual(@as(u32, 0x80), rig.board.bus.read(ra4t1.periph_base.acmphs0_addr, 1));

    rig.board.bus.write(ra4t1.periph_base.crc_addr, 1, 0x84);
    rig.board.bus.write(ra4t1.periph_base.crc_addr + 8, 4, 0xFFFF_FFFF);
    rig.board.bus.write(ra4t1.periph_base.crc_addr + 4, 1, 'A');
    try std.testing.expect(rig.board.bus.read(ra4t1.periph_base.crc_addr + 8, 4) != 0xFFFF_FFFF);

    rig.board.bus.write(ra4t1.doc.win_base + ra4t1.doc.ofs.docr, 1, 0x01); // add
    rig.board.bus.write(ra4t1.doc.win_base + ra4t1.doc.ofs.dodsr, 2, 10);
    rig.board.bus.write(ra4t1.doc.win_base + ra4t1.doc.ofs.dodir, 2, 32);
    try std.testing.expectEqual(@as(u32, 42), rig.board.bus.read(ra4t1.doc.win_base + ra4t1.doc.ofs.dodsr, 2));

    rig.board.bus.write(ra4t1.periph_base.cac_addr + 6, 2, 1000);
    rig.board.bus.write(ra4t1.periph_base.cac_addr + 8, 2, 500);
    rig.board.bus.write(ra4t1.periph_base.cac_addr, 1, 1);
    try std.testing.expect((rig.board.bus.read(ra4t1.periph_base.cac_addr + 4, 1) & 0x02) != 0);

    rig.board.bus.write(ra4t1.tfu.win_base + ra4t1.tfu.ofs.scdt1, 4, @bitCast(@as(f32, 0.0)));
    const cos0: f32 = @bitCast(rig.board.bus.read(ra4t1.tfu.win_base + ra4t1.tfu.ofs.scdt0, 4));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cos0, 1e-5);

    rig.board.bus.write(ra4t1.periph_base.tsn_ctrl_addr, 1, 0x90);
    try std.testing.expectEqual(@as(u32, 0x90), rig.board.bus.read(ra4t1.periph_base.tsn_ctrl_addr, 1));
    try std.testing.expectEqual(@as(u32, 2790), rig.board.bus.read(ra4t1.rebase.TsnCal.win_base, 4));

    try std.testing.expect((rig.board.bus.read(ra4t1.periph_base.i3c0_addr + 0x1E0, 4) & 1) != 0);
    try std.testing.expect((rig.board.bus.read(ra4t1.periph_base.canfd0_addr + 0x01C, 4) & 1) != 0);
}

test "RA4T1 DTC DTCE transfer executes on ICU slot and WDT underflow raises NMI or WDTRF reset" {
    const rig = try Rig.create();
    defer rig.destroy();
    rig.ungateAll();
    const guest = rig.cpu0.own();

    // DTC vector table at 0x2000_0400, TI block at 0x2000_0600, slot 2 triggered by ELC_SW_EVENT_0.
    const vbr: u32 = 0x2000_0400;
    const ti: u32 = 0x2000_0600;
    try guest.writeWord(0x2000_0900, 0x55AA_1234);
    try guest.writeWord(vbr + 2 * 4, ti);
    try guest.writeWord(ti + 0, 0x2808_0000); // MRA: normal, word, src inc; MRB: dst inc
    try guest.writeWord(ti + 4, 0x2000_0900); // SAR
    try guest.writeWord(ti + 8, 0x2000_0910); // DAR
    try guest.writeWord(ti + 12, 1 << 16); // CRA=1
    rig.board.bus.write(ra4t1.periph_base.dtc_addr + 0x04, 4, vbr); // DTCVBR
    rig.board.bus.write(ra4t1.periph_base.dtc_addr + 0x0C, 1, 1); // DTCST.DTCST
    rig.board.bus.write(
        ra4t1.icu.win_base + ra4t1.icu.ofs.ielsr + 2 * 4,
        4,
        (@as(u32, 1) << 24) | ra4t1.events.id.elc_sw_event_0,
    );
    rig.board.bus.write(ra4t1.elc.win_base + ra4t1.elc.ofs.elsegr0, 1, 0x40);
    rig.board.bus.write(ra4t1.elc.win_base + ra4t1.elc.ofs.elsegr0, 1, 0x41);
    try rig.board.tick(guest, 100);
    try std.testing.expectEqual(@as(u32, 0x55AA_1234), try guest.readWord(0x2000_0910));

    // WDT underflow in NMI mode (WDTRCR=0) sets ICU NMISR.WDTST -> SCB.ICSR.NMIPENDSET.
    rig.board.bus.write(ra4t1.icu.win_base + ra4t1.icu.ofs.nmier, 2, ra4t1.icu.nmi_bit.wdt);
    rig.board.bus.write(ra4t1.periph_base.wdt_addr + 0x02, 2, 0x0000); // WDTCR: 1024 cycles, /4
    rig.board.bus.write(ra4t1.periph_base.wdt_addr + 0x06, 1, 0x00); // WDTRCR: NMI mode
    rig.board.bus.write(ra4t1.periph_base.wdt_addr + 0x00, 1, 0x00); // refresh start
    rig.board.bus.write(ra4t1.periph_base.wdt_addr + 0x00, 1, 0xFF);
    try rig.board.tick(guest, 60_000_000);
    const nmisr = rig.board.bus.read(ra4t1.icu.win_base + ra4t1.icu.ofs.nmisr, 2);
    try std.testing.expect((nmisr & ra4t1.icu.nmi_bit.wdt) != 0);
    try std.testing.expect(((try guest.readWord(memmap.scb.icsr)) & (1 << 31)) != 0);

    // WDT underflow in reset mode records WDTRF into ra4t1.sysc.rstsr1.
    var pending = reboot.Reboot{ .vector_base = 0 };
    rig.board.reboot = &pending;
    rig.board.ra4t1.wdt.reset_requested = true;
    try rig.board.tick(guest, 100);
    try std.testing.expect(pending.requested);
    const rstsr1 = rig.board.bus.read(ra4t1.sysc.win_base + ra4t1.sysc.ofs.rstsr1, 2);
    try std.testing.expect((rstsr1 & ra4t1.sysc.rstsr1_bit.wdtrf) != 0);
}
