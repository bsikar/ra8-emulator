//! RA4T1 on-chip peripheral composition and board wiring helpers
//! (`R7FA4T1BB3CFM` / `FPB-RA4T1`, R01UH0999EJ0140 Rev.1.40; RA8EMU-A-71, RA8EMU-1600).
const std = @import("std");

const chip = @import("../../../root.zig");

const acmphs = chip.periph.acmphs;
const cac = chip.periph.cac;
const canfd = chip.periph.canfd;
const crc = chip.periph.crc;
const dma_bank = chip.periph.dma_bank;
const dmac = chip.periph.dmac;
const dtc = chip.periph.dtc;
const Guest = chip.core.cpu.memory.guest.Guest;
const i3c = chip.periph.i3c;
const iwdt = chip.periph.iwdt;
const poeg = chip.periph.poeg;
const registry = chip.periph.registry;
const tsn_ctrl = chip.periph.adc.tsn_ctrl;
const wdt = chip.periph.wdt;

pub const adc120 = @import("adc120.zig");
pub const dac12 = @import("dac12.zig");
pub const doc = @import("doc.zig");
pub const dtc_exec = @import("dtc_exec.zig");
pub const elc = @import("elc.zig");
pub const events = @import("events.zig");
pub const fcache = @import("fcache.zig");
pub const flash_ctrl = @import("flash_ctrl.zig");
pub const gpt = @import("gpt.zig");
pub const icu = @import("icu.zig");
pub const machine = @import("machine.zig").machine;
pub const mstp = @import("mstp.zig");
pub const port = @import("port.zig");
pub const pscu = @import("pscu.zig");
pub const rebase = @import("rebase.zig");
pub const sci = @import("sci.zig");
pub const snapshot = @import("snapshot.zig");
pub const spi = @import("spi.zig");
pub const sysc = @import("sysc.zig");
pub const tfu = @import("tfu.zig");
pub const timers = @import("timers.zig");

const part_number_text = "R7FA4T1BB3CFM   ";

pub const rom_addr = struct {
    pub const code_flash: u32 = 0x0000_0000;
    pub const code_flash_size: u32 = 256 * 1024;
    pub const factory_flash: u32 = 0x0100_80F0;
    pub const factory_flash_size: u32 = 0xC4;
    const uidr0: u32 = 0x0100_8190;
    const mcuver: u32 = 0x0100_81B0;
    pub const option_memory: u32 = 0x0100_A100;
    pub const option_memory_size: u32 = 0x200;
    pub const data_flash: u32 = 0x0800_0000;
    pub const data_flash_size: u32 = 4 * 1024;
};

pub const periph_base = struct {
    pub const dmac0: u32 = 0x4000_5000;
    pub const dma_bank_addr: u32 = 0x4000_5200;
    pub const dtc_addr: u32 = 0x4000_5400;
    pub const iwdt_addr: u32 = 0x4008_3200;
    pub const wdt_addr: u32 = 0x4008_3400;
    pub const cac_addr: u32 = 0x4008_3600;
    pub const poeg_addr: u32 = 0x4008_A000;
    pub const canfd0_addr: u32 = 0x400B_0000;
    pub const tsn_ctrl_addr: u32 = 0x400F_3000;
    pub const acmphs0_addr: u32 = 0x400F_4000;
    pub const crc_addr: u32 = 0x4010_8000;
    pub const i3c0_addr: u32 = 0x4011_F000;
};

const default_dma_bank: dma_bank.Bank = .{};

pub const State = struct {
    sysc: sysc.Sysc = .{},
    fcache: fcache.Fcache = .{},
    pscu: pscu.Pscu = .{},
    mstp: mstp.Mstp = .{},
    port: port.Port = .{},
    sci: sci.Sci = .{},
    icu: icu.Icu = .{},
    timers: timers.Timers = .{},
    flash_ctrl: flash_ctrl.FlashCtrl = .{},
    adc120: adc120.Adc120 = .{},
    dac12: dac12.Dac12 = .{},
    spi: spi.Spi = .{},
    elc: elc.Elc = .{},
    doc: doc.Doc = .{},
    tfu: tfu.Tfu = .{},
    poeg: poeg.Poeg = poeg.Poeg.init(),
    poeg_prev_disabled: [poeg.group_count]bool = @splat(false),
    wdt: wdt.Wdt = wdt.Wdt.init(),
    iwdt: iwdt.Iwdt = iwdt.Iwdt.init(),
    wdt_prev_underflows: u32 = 0,
    iwdt_prev_underflows: u32 = 0,
    dma_bank: dma_bank.Bank = .{},
    dmac: dmac.Dmac = dmac.Dmac.init(&default_dma_bank),
    dtc: dtc.Dtc = dtc.Dtc.init(),
    i3c: i3c.I3c = .{},
    canfd: canfd.Canfd = canfd.Canfd.init(),
    acmphs: acmphs.Acmphs = acmphs.Acmphs.init(),
    crc: crc.Crc = crc.Crc.init(),
    cac: cac.Cac = cac.Cac.init(),
    tsn_ctrl: tsn_ctrl.TsnCtrl = tsn_ctrl.TsnCtrl.init(),
    tsn_cal: rebase.TsnCal = rebase.TsnCal.init(),

    /// Bind internal guard pointers (`PRCR.PRC4`, `POEG`, `DMAC` bank) to live `self`.
    pub fn bindSelf(self: *State) void {
        self.pscu.protection = &self.sysc;
        self.fcache.protection = &self.sysc;
        self.port.protection = &self.sysc;
        self.timers.shutoff = &self.poeg;
        self.dmac.bank = &self.dma_bank;
    }

    pub fn bindMemory(self: *State, memory: Guest) void {
        self.bindSelf();
        self.flash_ctrl.memory = memory;
        self.dmac.memory = memory.asInitiator(.dmac);
    }

    pub fn bindIrq(self: *State) void {
        self.sci.irq_sink = null;
    }

    pub fn attachToBus(self: *State, bus: *registry.Bus) !void {
        self.bindSelf();
        self.bindIrq();
        bus.gate = self.mstp.gate();
        try self.attachCoreBlocks(bus);
        try self.attachExtendedBlocks(bus);
    }

    fn attachCoreBlocks(self: *State, bus: *registry.Bus) !void {
        try bus.add(self.mstp.block());
        try bus.add(self.sysc.block());
        try bus.add(self.fcache.block());
        try bus.add(self.pscu.block());
        try bus.add(self.port.portBlock());
        try bus.add(self.port.pfsBlock());
        try bus.add(self.sci.block0());
        try bus.add(self.sci.block9());
        try bus.add(self.icu.block());
        try bus.add(self.timers.gptBlock());
        try bus.add(self.timers.agtBlock());
        try bus.add(self.flash_ctrl.cmdBlock());
        try bus.add(self.flash_ctrl.regBlock());
        try bus.add(self.flash_ctrl.sramBlock());
    }

    fn attachExtendedBlocks(self: *State, bus: *registry.Bus) !void {
        try bus.add(self.adc120.block());
        try bus.add(self.dac12.block());
        try bus.add(self.spi.block0());
        try bus.add(self.spi.block1());
        try bus.add(self.elc.block());
        try bus.add(self.doc.block());
        try bus.add(self.tfu.block());
        try bus.add(self.tsn_cal.block());
        try self.attachRebasedBlocks(bus);
    }

    fn attachRebasedBlocks(self: *State, bus: *registry.Bus) !void {
        try bus.add(rebase.block(
            poeg.Poeg,
            "RA4T1 POEG",
            periph_base.poeg_addr,
            poeg.win_base,
            poeg.win_span,
            &self.poeg,
        ));
        try bus.add(rebase.block(wdt.Wdt, "RA4T1 WDT", periph_base.wdt_addr, wdt.win_base, wdt.win_span, &self.wdt));
        try bus.add(rebase.block(
            iwdt.Iwdt,
            "RA4T1 IWDT",
            periph_base.iwdt_addr,
            iwdt.win_base,
            iwdt.win_span,
            &self.iwdt,
        ));
        try bus.add(rebase.block(dmac.Dmac, "RA4T1 DMAC", periph_base.dmac0, dmac.win_base, dmac.win_span, &self.dmac));
        try bus.add(rebase.block(
            dma_bank.Bank,
            "RA4T1 DMA",
            periph_base.dma_bank_addr,
            dma_bank.win_base,
            dma_bank.win_span,
            &self.dma_bank,
        ));
        try bus.add(rebase.block(dtc.Dtc, "RA4T1 DTC", periph_base.dtc_addr, dtc.win_base, dtc.win_span, &self.dtc));
        try bus.add(rebase.block(i3c.I3c, "RA4T1 I3C0", periph_base.i3c0_addr, i3c.win_base, i3c.win_span, &self.i3c));
        try bus.add(rebase.block(
            canfd.Canfd,
            "RA4T1 CANFD0",
            periph_base.canfd0_addr,
            canfd.regs.unit0_base,
            canfd.win_span,
            &self.canfd,
        ));
        try bus.add(rebase.block(
            acmphs.Acmphs,
            "RA4T1 ACMPHS",
            periph_base.acmphs0_addr,
            acmphs.win_base,
            3 * acmphs.stride,
            &self.acmphs,
        ));
        try bus.add(rebase.block(crc.Crc, "RA4T1 CRC", periph_base.crc_addr, crc.win_base, crc.win_span, &self.crc));
        try bus.add(rebase.block(cac.Cac, "RA4T1 CAC", periph_base.cac_addr, cac.win_base, cac.win_span, &self.cac));
        try bus.add(rebase.block(
            tsn_ctrl.TsnCtrl,
            "RA4T1 TSN_CTRL",
            periph_base.tsn_ctrl_addr,
            tsn_ctrl.win_base,
            tsn_ctrl.win_span,
            &self.tsn_ctrl,
        ));
    }

    /// Execute ELC link targets triggered by `event_no`.
    pub fn applyElcLinks(self: *State, event_no: u16) void {
        const hits = self.elc.conduct(event_no);
        if (hits == 0) return;
        if ((hits & (1 << elc.slot.adc0_a)) != 0) self.adc120.triggerGroupA();
        if ((hits & (1 << elc.slot.adc0_b)) != 0) self.adc120.triggerGroupB();
        if ((hits & (1 << elc.slot.dac0)) != 0) self.dac12.triggerConversion();
        if ((hits & (1 << elc.slot.gpt_a)) != 0) self.timers.gpt[0].gtcr |= 1;
        if ((hits & (1 << elc.slot.gpt_b)) != 0) self.timers.gpt[0].gtcr &= ~@as(u32, 1);
        if ((hits & (1 << elc.slot.gpt_c)) != 0) self.timers.gpt[0].gtcnt = 0;
        for (0..poeg.group_count) |g| {
            const bit: u32 = @as(u32, 1) << @intCast(elc.slot.poeg0 + g);
            if ((hits & bit) != 0) {
                const addr = poeg.win_base + @as(u32, @intCast(g)) * poeg.group_stride;
                self.poeg.write(addr, 4, self.poeg.read(addr, 4) | 0x08);
            }
        }
    }

    /// Trigger armed DMAC channels matching `ICU.DELSR0..7` for `event_no`.
    pub fn triggerDmacForEvent(self: *State, event_no: u16) void {
        const mask = self.icu.dmacMaskFor(event_no);
        if (mask == 0) return;
        for (0..8) |ch| {
            if ((mask & (@as(u8, 1) << @intCast(ch))) != 0 and self.dmac.channels[ch].armed()) {
                self.dmac.request(ch, false);
            }
        }
    }

    /// Poll edge-triggered POEG shutoffs and WDT/IWDT non-reset underflows into `due`.
    pub fn pollStatusEvents(self: *State, due: *events.Due) void {
        for (0..poeg.group_count) |g| {
            const now_dis = self.poeg.groups[g].disabled();
            if (now_dis and !self.poeg_prev_disabled[g]) {
                due.push(@intCast(events.id.poeg0_event + g));
            }
            self.poeg_prev_disabled[g] = now_dis;
        }
        if (self.wdt.underflows != self.wdt_prev_underflows) {
            self.wdt_prev_underflows = self.wdt.underflows;
            if (self.wdt.wdtrcr & wdt.reset_control.rstirqs == 0) {
                _ = self.icu.raiseNmi(icu.nmi_bit.wdt);
                due.push(events.id.wdt_underflow);
            }
        }
        if (self.iwdt.underflows != self.iwdt_prev_underflows) {
            self.iwdt_prev_underflows = self.iwdt.underflows;
            if (self.iwdt.iwdtrcr & iwdt.reset_control.rstirqs == 0) {
                _ = self.icu.raiseNmi(icu.nmi_bit.iwdt);
                due.push(events.id.iwdt_underflow);
            }
        }
    }
};

/// Populate erased flash defaults (`0xFF`), Option-Setting Memory (`0xFF`),
/// and read-only Factory Flash (`PNR0..3` `"R7FA4T1BB3CFM   "`, `UIDR`, `MCUVER`).
pub fn seedRom(memory: Guest) !void {
    try fillErased(memory, rom_addr.code_flash, rom_addr.code_flash_size);
    try fillErased(memory, rom_addr.data_flash, rom_addr.data_flash_size);
    try fillErased(memory, rom_addr.option_memory, rom_addr.option_memory_size);
    try fillErased(memory, rom_addr.factory_flash, rom_addr.factory_flash_size);
    try memory.program(rom_addr.factory_flash, part_number_text);
    try memory.program(rom_addr.uidr0, "RA4T1-EMU-000001");
    try memory.program(rom_addr.mcuver, &.{0x01});
}

fn fillErased(memory: Guest, base: u32, size: u32) !void {
    const ff: [4096]u8 = @splat(0xFF);
    var offset: u32 = 0;
    while (offset < size) {
        const chunk = @min(size - offset, ff.len);
        try memory.program(base + offset, ff[0..chunk]);
        offset += chunk;
    }
}

const catalog = chip.core.machine.catalog;
const test_periph = chip.periph;
const ra4t1 = @This();

test "RA4T1 State attaches cleanly onto peripheral Bus and seeds ROM" {
    var store = try chip.core.cpu.memory.store.Store.initFor(null, catalog.ra4t1.memory);
    defer store.deinit();
    const guest = chip.core.cpu.memory.guest.Guest{ .store = &store };
    try ra4t1.seedRom(guest);

    var pnr: [16]u8 = undefined;
    try guest.read(0x0100_80F0, &pnr);
    try std.testing.expectEqualStrings("R7FA4T1BB3CFM   ", &pnr);

    var bus = test_periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.windows = catalog.ra4t1.memory.mmio;
    bus.unknown = catalog.ra4t1.memory.unknown_mmio;

    var state: ra4t1.State = .{};
    try state.attachToBus(&bus);
    try std.testing.expectEqual(@as(u32, 0x2200_2222), bus.read(0x4001_E020, 4));
    try std.testing.expect(bus.tryRead(0x5011_8900, 1) == null);
    try std.testing.expect(bus.tryRead(0x4018_0000, 4) == null);
}

test {
    _ = adc120;
    _ = dac12;
    _ = doc;
    _ = dtc_exec;
    _ = elc;
    _ = events;
    _ = fcache;
    _ = flash_ctrl;
    _ = gpt;
    _ = icu;
    _ = mstp;
    _ = port;
    _ = pscu;
    _ = rebase;
    _ = sci;
    _ = spi;
    _ = sysc;
    _ = tfu;
    _ = timers;
}

test "RA4T1 peripheral blocks have zero overlaps, valid bounds, and fit under max_blocks" {
    var bus = test_periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.windows = catalog.ra4t1.memory.mmio;
    bus.unknown = catalog.ra4t1.memory.unknown_mmio;

    var state: ra4t1.State = .{};
    try state.attachToBus(&bus);
    try std.testing.expectEqual(@as(usize, 34), bus.count);
    try std.testing.expect(bus.count < test_periph.registry.max_blocks);
    for (bus.blocks[0..bus.count], 0..) |b, i| {
        try std.testing.expect(b.name.len > 0);
        try std.testing.expect(b.size > 0);
        try std.testing.expect(b.end() <= (@as(u64, 1) << 32));
        try std.testing.expect(catalog.ra4t1.memory.inMmio(b.base, b.size));
        for (bus.blocks[i + 1 .. bus.count]) |o| {
            try std.testing.expect(!(b.base < o.end() and o.base < b.end()));
        }
    }
    try std.testing.expectEqual(@as(u8, 0), catalog.ra4t1.primary().scs.sau_regions);
    try std.testing.expect(catalog.ra4t1.primary().scs.irq_lines >= 96);
}

test "RA4T1 pollStatusEvents suppresses NMI and ICU events when WDT/IWDT RSTIRQS=1" {
    var state: State = .{};
    state.wdt.wdtrcr = wdt.reset_control.rstirqs;
    state.wdt.underflows = 1;
    state.wdt.reset_requested = false; // simulates takeResetRequests clearing flag first
    state.iwdt.iwdtrcr = iwdt.reset_control.rstirqs;
    state.iwdt.underflows = 1;
    state.iwdt.reset_requested = false;

    var due: events.Due = .{};
    state.pollStatusEvents(&due);
    try std.testing.expectEqual(@as(usize, 0), due.len);
    try std.testing.expectEqual(@as(u16, 0), state.icu.nmisr);

    // Non-reset mode (RSTIRQS=0) raises NMI and ICU events.
    state.wdt.wdtrcr = 0;
    state.wdt.underflows = 2;
    state.pollStatusEvents(&due);
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(events.id.wdt_underflow, due.slice()[0]);
    try std.testing.expect(state.icu.nmisr & icu.nmi_bit.wdt != 0);
}
