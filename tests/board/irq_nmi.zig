//! RA8EMU-1591: per-channel peripheral ICU IRQs, NMI delivery into SCB.ICSR
//! and NVIC dispatch, and GPIO `setInput()` pin-edge IRQ routing.
const std = @import("std");

const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const cac = ra8.chip.periph.cac;
const ceu = ra8.chip.periph.ceu;
const doc = ra8.chip.periph.doc;
const drw = ra8.chip.periph.drw;
const glcdc = ra8.chip.periph.glcdc;
const gpt = ra8.chip.periph.gpt;
const Guest = ra8.chip.core.cpu.memory.guest.Guest;
const i3c = ra8.chip.periph.i3c;
const icu = ra8.chip.periph.icu;
const ipc = ra8.chip.periph.ipc;
const lvd = ra8.chip.periph.lvd;
const memmap = ra8.chip.core.memmap;
const nvic_mod = ra8.chip.periph.nvic;
const pdctr = ra8.chip.periph.pdctr;
const pfs = ra8.chip.periph.pfs;
const prcr = ra8.chip.periph.prcr;
const riic = ra8.chip.periph.riic;
const sci = ra8.chip.periph.sci;
const sdhi = ra8.chip.periph.sdhi;
const spi = ra8.chip.periph.spi;
const ssie = ra8.chip.periph.ssie;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wdt = ra8.chip.periph.wdt;
const wiring = ra8.board.wiring;

const Rig = struct {
    store: Store,
    board: *Board,

    fn init() !Rig {
        var store = try Store.init(null);
        errdefer store.deinit();
        const b = try std.testing.allocator.create(Board);
        errdefer std.testing.allocator.destroy(b);
        b.* = Board.init(std.testing.allocator);
        errdefer b.deinit();
        try wiring.attachBlocks(b, .{ .store = &store });
        for (0..5) |i| {
            b.bus.write(0x4020_3000 + @as(u32, @intCast(i * 4)), 4, 0);
        }
        return .{ .store = store, .board = b };
    }

    fn deinit(self: *Rig) void {
        self.board.deinit();
        std.testing.allocator.destroy(self.board);
        self.store.deinit();
    }

    fn guest(self: *Rig) Guest {
        return .{ .store = &self.store };
    }

    fn link(self: *Rig, slot: usize, event_id: u16) void {
        self.board.events.write(icu.slotAddress(slot), 4, event_id);
    }

    fn isPending(self: *Rig, slot: usize) !bool {
        const word = try self.guest().readWord(memmap.nvic.ispr + 4 * @as(u32, @intCast(slot / 32)));
        return (word & (@as(u32, 1) << @intCast(slot % 32))) != 0;
    }

    fn powerGraphics(self: *Rig) void {
        self.board.bus.write(prcr.win_base, 2, prcr.unlockWord(pdctr.guard));
        self.board.bus.write(pdctr.Domain.graphics.base(), 1, 0);
    }
};

const FakeCpu = struct {
    const Name = enum { pc, sp, lr, r0, r1, r2, r3, r12, xpsr, primask, psp };
    guest: Guest,
    regs: std.EnumArray(Name, u32) = std.EnumArray(Name, u32).init(.{
        .pc = memmap.sram_base + 0x100,
        .sp = memmap.sram_base + 0x1000,
        .lr = 0,
        .r0 = 1,
        .r1 = 2,
        .r2 = 3,
        .r3 = 4,
        .r12 = 12,
        .xpsr = 0x0100_0000,
        .primask = 1,
        .psp = 0,
    }),

    pub fn readWord(self: *FakeCpu, addr: u32) !u32 {
        return self.guest.readWord(addr);
    }

    pub fn writeWord(self: *FakeCpu, addr: u32, val: u32) !void {
        return self.guest.writeWord(addr, val);
    }

    pub fn register(self: *FakeCpu, which: Name) !u32 {
        return self.regs.get(which);
    }

    pub fn setRegister(self: *FakeCpu, which: Name, val: u32) !void {
        self.regs.set(which, val);
    }
};

test "RA8EMU-1591: non-console SCI2 RXI, TXI, TEI, and ERI reach ICU and NVIC" {
    var rig = try Rig.init();
    defer rig.deinit();
    const ev = sci.event.forChannel(2, sci.console_channel, sci.event.ra8d2_console);
    try std.testing.expectEqual(@as(u16, 0x2C4 + 2 * 7), ev.rxi);
    rig.link(0, ev.rxi);
    rig.link(1, ev.txi);
    rig.link(2, ev.tei);
    rig.link(3, ev.eri);

    const ch2 = sci.win_base + 2 * sci.stride;
    const ccr0_val = sci.ccr0.re | sci.ccr0.te | sci.ccr0.rie | sci.ccr0.tie | sci.ccr0.teie;
    rig.board.bus.write(ch2 + sci.off_ccr0, 4, ccr0_val);
    _ = rig.board.serial.channels[2].rx.push("Z");
    rig.board.serial.channels[2].errors.overrun = true;

    try rig.board.tick(rig.guest(), 100);
    for (0..4) |slot| {
        try std.testing.expect(rig.board.events.links[slot] & icu.field.ir != 0);
        try std.testing.expect(try rig.isPending(slot));
    }
}

test "RA8EMU-1591: GPT1 compare-match A/B and OVF reach ICU while GPT0 OVF stays 0x0C1" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.link(0, gpt.event.gpt0_overflow);
    rig.link(1, gpt.event.compareA(1));
    rig.link(2, gpt.event.compareB(1));
    rig.link(3, gpt.event.overflow(1));

    const g0 = gpt.win_base;
    rig.board.bus.write(g0 + gpt.off.gtpr, 4, 20);
    rig.board.bus.write(g0 + gpt.off.gtcr, 4, gpt.control.cst);

    const g1 = gpt.win_base + gpt.stride;
    rig.board.bus.write(g1 + gpt.off.gtpr, 4, 50);
    rig.board.bus.write(g1 + gpt.compare.off.gtccra, 4, 15);
    rig.board.bus.write(g1 + gpt.compare.off.gtccrb, 4, 35);
    rig.board.bus.write(g1 + gpt.off.gtcr, 4, gpt.control.cst);

    try rig.board.tick(rig.guest(), 50_000);
    for (0..4) |slot| {
        try std.testing.expect(rig.board.events.links[slot] & icu.field.ir != 0);
        try std.testing.expect(try rig.isPending(slot));
    }
}

test "RA8EMU-1591: SPI_B, RIIC, I3C, SDHI, SSIE, DOC, and CAC dueEvents route to ICU" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.link(0, spi.event.txi(0));
    rig.link(1, riic.event.txi(0));
    rig.link(2, i3c.flags.event.tx);
    rig.link(3, sdhi.regs.event.accs(0));
    rig.link(4, ssie.event.ssi0_txi);
    rig.link(5, doc.event_int);
    rig.link(6, cac.event.mendf);

    // SPI0 TXI
    rig.board.bus.write(spi.win_base + 0x08, 4, 0x0000_0001 | spi.field.sptie);
    // RIIC0 TXI (ICE + ICIER.TIE + START)
    rig.board.bus.write(riic.win_base + riic.reg.iccr1, 1, riic.flags.iccr1.ice);
    rig.board.bus.write(riic.win_base + riic.reg.icier, 1, riic.flags.icier.tie);
    rig.board.bus.write(riic.win_base + riic.reg.iccr2, 1, riic.flags.iccr2.st);
    // I3C TX (NTIE.TDBEF0)
    rig.board.bus.write(i3c.win_base + i3c.flags.reg.ntie, 4, i3c.flags.ntst.tdbef0);
    // SDHI0 ACCS (unmask RESPEND + send CMD0)
    rig.board.bus.write(sdhi.win_base + sdhi.regs.off.sd_info1_mask, 4, 0);
    rig.board.bus.write(sdhi.win_base + sdhi.regs.off.sd_cmd, 4, 0);
    // SSIE0 TXI (TIE + TEN)
    rig.board.bus.write(ssie.win_base + 0x10, 4, ssie.field.tie);
    rig.board.bus.write(ssie.win_base + ssie.off_ssicr, 4, ssie.field.ten);
    // DOC overflow (16-bit add 0xFFFF + 1)
    rig.board.bus.write(doc.win_base + doc.off_docr, 1, @backingInt(doc.Mode.add));
    rig.board.bus.write(doc.win_base + doc.off_dodsr0, 2, 0xFFFF);
    rig.board.bus.write(doc.win_base + doc.off_dodir, 2, 1);
    // CAC measurement end
    rig.board.bus.write(cac.win_base + 0x08, 2, 100);
    rig.board.bus.write(cac.win_base + 0x06, 2, 200);
    rig.board.bus.write(cac.win_base + 0x03, 1, 0x02);
    rig.board.bus.write(cac.win_base + 0x00, 1, 0x01);

    try rig.board.tick(rig.guest(), 100);
    for (0..7) |slot| {
        try std.testing.expect(rig.board.events.links[slot] & icu.field.ir != 0);
        try std.testing.expect(try rig.isPending(slot));
    }
}

test "RA8EMU-1591: GLCDC VPOS, DRW IRQ, and CEU CEUI route to ICU and NVIC" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.powerGraphics();
    rig.link(0, glcdc.sys.event.vpos);
    rig.link(1, drw.regs.irq_event);
    rig.link(2, ceu.event_ceui);

    // GLCDC VPOS
    const clk = (1 << 8) | glcdc.sys.clock.enable | 2;
    rig.board.bus.write(glcdc.win_base + glcdc.sys.off.panel_clk, 4, clk);
    rig.board.bus.write(glcdc.win_base + glcdc.sys.off.dtcten, 4, glcdc.sys.state.vpos);
    rig.board.bus.write(glcdc.win_base + glcdc.sys.off.inten, 4, glcdc.sys.state.vpos);
    rig.board.display.frameEvent();

    // DRW render completion IRQ
    rig.board.bus.write(drw.win_base + drw.off.irqctl, 4, drw.regs.irq.enum_en);
    rig.board.bus.write(drw.win_base + drw.off.control2, 4, 0x0200);
    rig.board.bus.write(drw.win_base + drw.off.color1, 4, 0xFFFF_0000);
    rig.board.bus.write(drw.win_base + drw.off.size, 4, (2 << 16) | 2);
    rig.board.bus.write(drw.win_base + drw.off.pitch, 4, 2);
    rig.board.bus.write(drw.win_base + drw.off.origin, 4, memmap.sram_base + 0x1000);
    const drw_st = rig.board.bus.read(drw.win_base + drw.off.control, 4);
    try std.testing.expect(drw_st & drw.regs.irq.status_enum != 0);

    // CEU capture end IRQ
    rig.board.bus.write(ceu.win_base + ceu.off.capwr, 4, (2 << 16) | 4);
    rig.board.bus.write(ceu.win_base + ceu.off.cdayr, 4, memmap.sram_base + 0x2000);
    rig.board.bus.write(ceu.win_base + ceu.off.ceier, 4, 1);
    rig.board.bus.write(ceu.win_base + ceu.off.capsr, 4, ceu.field.capture_enable);

    try rig.board.tick(rig.guest(), 100);
    for (0..3) |slot| {
        try std.testing.expect(rig.board.events.links[slot] & icu.field.ir != 0);
        try std.testing.expect(try rig.isPending(slot));
    }
    rig.board.bus.write(drw.win_base + drw.off.irqctl, 4, drw.regs.irq.enum_clr);
    const drw_after = rig.board.bus.read(drw.win_base + drw.off.control, 4);
    try std.testing.expectEqual(@as(u32, 0), drw_after & drw.regs.irq.status_enum);
}

test "RA8EMU-1591: WDT RSTIRQS=0 asserts NMISR and SCB.ICSR.NMIPENDSET and dispatches NMI under PRIMASK=1" {
    var rig = try Rig.init();
    defer rig.deinit();

    rig.board.bus.write(icu.nmi.base + icu.nmi.off.nmier, 4, icu.nmi.bit.wdt);
    rig.board.bus.write(wdt.win_base + wdt.off.wdtrcr, 1, 0);
    rig.board.bus.write(wdt.win_base + wdt.off.wdtcr, 2, wdt.controlWord(0, 0, 3, 3));
    rig.board.bus.write(wdt.win_base + wdt.off.wdtrr, 1, wdt.refresh.first);
    rig.board.bus.write(wdt.win_base + wdt.off.wdtrr, 1, wdt.refresh.second);
    rig.board.watchdog.counter = 0;
    rig.board.watchdog.count();

    try rig.board.tick(rig.guest(), 100);
    try std.testing.expect(rig.board.bus.read(icu.nmi.base + icu.nmi.off.nmisr, 4) & icu.nmi.bit.wdt != 0);
    const icsr = try rig.guest().readWord(memmap.scb.icsr);
    try std.testing.expect(icsr & nvic_mod.nmi.icsr_pendset != 0);

    const vtor: u32 = memmap.sram_base + 0x400;
    const handler: u32 = memmap.sram_base + 0x601;
    try rig.guest().writeWord(memmap.scb.vtor, vtor);
    try rig.guest().writeWord(vtor + 8, handler);
    var core = nvic_mod.Nvic{};
    var cpu: FakeCpu = .{ .guest = rig.guest() };
    const entered = try core.dispatch(&cpu);
    try std.testing.expectEqual(@as(?u16, nvic_mod.nmi.number), entered);
    try std.testing.expectEqual(handler & ~@as(u32, 1), try cpu.register(.pc));
    const icsr_after = try rig.guest().readWord(memmap.scb.icsr);
    try std.testing.expectEqual(@as(u32, 0), icsr_after & nvic_mod.nmi.icsr_pendset);
}

test "RA8EMU-1591: IWDT, LVD, SRAM-ECC, and IPC NMI sources assert NMISR and NMIPENDSET" {
    var rig = try Rig.init();
    defer rig.deinit();

    const mask = icu.nmi.bit.iwdt | icu.nmi.bit.pvd1 | icu.nmi.bit.sram_ecc | icu.nmi.bit.ipc;
    rig.board.bus.write(icu.nmi.base + icu.nmi.off.nmier, 4, mask);

    rig.board.heartbeat.armed = true;
    rig.board.heartbeat.counter = 1;
    rig.board.heartbeat.tick();
    rig.board.bus.write(lvd.at(0, .cmpcr), 1, 0x09);
    rig.board.bus.write(lvd.at(0, .cmpcr), 1, lvd.compare.enable | 0x09);
    rig.board.bus.write(lvd.at(0, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe | lvd.control.rie);
    rig.board.ecc.inject(0, .uncorrectable);
    rig.board.bus.write(ipc.win_base + ipc.sync.nmi.base + 0x04, 4, ipc.sync.nmi.bit);

    try rig.board.tick(rig.guest(), 100);
    const nmisr = rig.board.bus.read(icu.nmi.base + icu.nmi.off.nmisr, 4);
    try std.testing.expectEqual(mask, nmisr & mask);
    const icsr = try rig.guest().readWord(memmap.scb.icsr);
    try std.testing.expect(icsr & nvic_mod.nmi.icsr_pendset != 0);
}

test "RA8EMU-1591: gpio.setInput() latches ISEL pin edges and deduplicates touch_input" {
    var rig = try Rig.init();
    defer rig.deinit();

    const port: u8 = 0;
    const pin: u4 = 9;
    const irq_ch = pfs.capabilities.get(port, pin).irq.?;
    rig.link(5, icu.irqcr.eventFor(irq_ch));
    rig.board.events.pins.pins[irq_ch] = icu.pin_irq.sense.falling;

    rig.board.pins.setInput(port, pin, true);
    rig.board.pins.setInput(port, pin, false);
    try rig.board.tick(rig.guest(), 100);
    try std.testing.expectEqual(@as(u64, 0), rig.board.events.raised);

    // Unlock PMISC.PWPRS (0x4040_0D14) and set PmnPFS.ISEL (bit 14).
    const pwpr_addr: u32 = 0x4040_0D00 + pfs.protect.off.pwprs;
    const pfs_addr: u32 = pfs.win_base + (@as(u32, port) * 16 + @as(u32, pin)) * 4;
    rig.board.bus.write(pwpr_addr, 1, 0);
    rig.board.bus.write(pwpr_addr, 1, 0x40);
    rig.board.bus.write(pfs_addr, 4, icu.pin_irq.isel);

    rig.board.pins.setInput(port, pin, true);
    rig.board.pins.setInput(port, pin, false);
    try rig.board.tick(rig.guest(), 100);
    try std.testing.expectEqual(@as(u64, 1), rig.board.events.raised);
    try std.testing.expect(rig.board.events.links[5] & icu.field.ir != 0);
    try std.testing.expect(try rig.isPending(5));

    // Deduplicate identical edge pushed via both touch_input and pins.setInput.
    rig.board.events.write(icu.slotAddress(5), 4, icu.irqcr.eventFor(irq_ch));
    rig.board.pins.setInput(port, pin, true);
    rig.board.pins.setInput(port, pin, false);
    rig.board.touch_input.edges.push(.{ .channel = irq_ch, .port = port, .pin = pin, .falling = true });
    try rig.board.tick(rig.guest(), 100);
    try std.testing.expectEqual(@as(u64, 2), rig.board.events.raised);
}
