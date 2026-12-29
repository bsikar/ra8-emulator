//! Low-power mode entry/wake, watchdog low-power freeze, voltage-monitor reset,
//! and NMI routing for `Board` (RA8EMU-1603).
const std = @import("std");

const chip = @import("ra8_chip");

const Board = @import("board.zig").Board;
const boundary = @import("boundary.zig");
const test_wiring = @import("wiring.zig");

const Guest = chip.core.cpu.memory.guest.Guest;
const icu_nmi = chip.periph.icu.nmi;
const lpm = chip.periph.lpm;

/// Update the board supply rail voltage (mV) and re-evaluate PVD1/2/4/5.
pub fn setRailMv(self: *Board, millivolts: u16) void {
    self.monitors.setRail(millivolts);
}

/// Synchronize LPM Sleep / Software Standby / Deep Software Standby state from
/// the CPU's WFI state and `SCB.SCR.SLEEPDEEP`, and update WDT/IWDT freeze.
pub fn syncLowPower(self: *Board, waiting: bool, core: Guest) void {
    const scr = core.readWord(lpm.scb_scr_addr) catch 0;
    const sleepdeep = (scr & lpm.scb_scr_sleepdeep) != 0;
    _ = self.low_power.updateWait(waiting, sleepdeep);
    syncWatchdogFreeze(self);
}

/// Apply `WDTCSTPR.SLCSTP` / `IWDTCSTPR.SLCSTP` and standby freeze state.
pub fn syncWatchdogFreeze(self: *Board) void {
    const in_sleep = self.low_power.inSleep();
    const in_standby = self.low_power.stopsPeripherals();
    self.watchdog.setLowPower(in_sleep, in_standby);
    self.ext.watchdog1.setLowPower(in_sleep, in_standby);
    self.heartbeat.setLowPower(in_sleep or in_standby);
}

/// Evaluate whether `event` may wake Software Standby / Deep Software Standby.
/// Returns `true` if the event should proceed to the ICU/DTC; returns `false`
/// if suppressed while in standby or consumed by a Deep Standby wake reset.
pub fn allowEvent(self: *Board, event: u16) bool {
    if (self.low_power.inDeepStandby()) {
        const slot = lpm.wake.dpsSlot(event) orelse return false;
        if (!self.standby_cancel.enabled(slot.index, slot.mask)) return false;
        self.standby_cancel.latchFlag(slot.index, slot.mask);
        self.low_power.exitLowPower();
        syncWatchdogFreeze(self);
        boundary.resetForFrom(self, .deep_standby, .cpu0);
        return false;
    }
    if (self.low_power.inSoftwareStandby()) {
        if (!lpm.wake.wupenAllowed(self.events.nmi.wake, event)) return false;
        self.low_power.exitLowPower();
        syncWatchdogFreeze(self);
        return true;
    }
    if (self.low_power.inSleep()) {
        self.low_power.exitLowPower();
        syncWatchdogFreeze(self);
    }
    return true;
}

/// Drain IWDT (`RSTIRQS=0`) and PVD1/PVD2 (`RI=0, IRQSEL=0`) NMI requests into
/// `ICU.NMISR` and pend `SCB.ICSR.NMIPENDSET`, honoring LPM standby wake masks.
pub fn drainNmis(self: *Board, core: Guest) !void {
    var mask = self.monitors.takeNmiMask();
    if (self.heartbeat.takeNmi()) mask |= icu_nmi.bit.iwdt;
    if (mask == 0) return;

    if (self.low_power.inDeepStandby()) {
        _ = handleDeepNmi(self, mask);
        return;
    }
    if (self.low_power.inSoftwareStandby()) {
        mask = lpm.wake.wupenNmiAllowed(self.events.nmi.wake, mask);
        if (mask == 0) return;
        self.low_power.exitLowPower();
        syncWatchdogFreeze(self);
    } else if (self.low_power.inSleep()) {
        self.low_power.exitLowPower();
        syncWatchdogFreeze(self);
    }
    if (self.events.nmi.raise(mask)) try icu_nmi.pendNmi(&core);
}

fn handleDeepNmi(self: *Board, mask: u32) bool {
    const bits = [_]u32{ icu_nmi.bit.pvd1, icu_nmi.bit.pvd2, icu_nmi.bit.nmi_pin, icu_nmi.bit.iwdt };
    var woke = false;
    for (bits) |bit| {
        if ((mask & bit) == 0) continue;
        const slot = lpm.wake.dpsNmiSlot(bit) orelse continue;
        if (!self.standby_cancel.enabled(slot.index, slot.mask)) continue;
        self.standby_cancel.latchFlag(slot.index, slot.mask);
        woke = true;
    }
    if (!woke) return false;
    self.low_power.exitLowPower();
    syncWatchdogFreeze(self);
    boundary.resetForFrom(self, .deep_standby, .cpu0);
    return true;
}

/// Drain unmasked PVD1/2/4/5 reset requests (honoring `SYRSTMSK2`).
pub fn takeVoltageResets(self: *Board, issuer: chip.periph.registry.Issuer) void {
    const mask_pvd1 = self.causes.masks.pvd1Masked();
    const mask_pvd2 = self.causes.masks.pvd2Masked();
    while (self.monitors.takeResetMasked(mask_pvd1, mask_pvd2)) |source| {
        boundary.resetForFrom(self, source, issuer);
    }
}

/// PVD bus window bound to `self` so td(E-A) stabilization sees live mid-chunk time.
pub fn monitorsBlock(self: *Board, raw: chip.periph.registry.Block) chip.periph.registry.Block {
    return .{
        .name = raw.name,
        .base = raw.base,
        .size = raw.size,
        .context = self,
        .readFn = monitorsReadThunk,
        .writeFn = monitorsWriteThunk,
    };
}

fn monitorsReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Board = @ptrCast(@alignCast(context));
    self.monitors.advanceTo(boundary.liveNowNs(self));
    return self.monitors.read(address, width);
}

fn monitorsWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Board = @ptrCast(@alignCast(context));
    self.monitors.advanceTo(boundary.liveNowNs(self));
    self.monitors.write(address, width, value);
}

const power = @This();

const acmphs = chip.periph.acmphs;
const dac = chip.periph.dac;
const icu = chip.periph.icu;
const iwdt = chip.periph.iwdt;
const lvd = chip.periph.lvd;
const prcr = chip.periph.prcr;
const reboot_mod = chip.core.reboot;
const reset = chip.periph.reset;
const syrstmsk = chip.periph.syrstmsk;
const ulpt = chip.periph.ulpt;
const wdt = chip.periph.wdt;

const Fixture = struct {
    store: chip.core.cpu.memory.store.Store,
    board: Board,
    reboot: reboot_mod.Reboot = .{},

    fn init(self: *Fixture) !void {
        self.store = try chip.core.cpu.memory.store.Store.init(null);
        errdefer self.store.deinit();
        self.board = Board.init(std.testing.allocator);
        errdefer self.board.deinit();
        self.reboot = .{};
        self.board.reboot = &self.reboot;
        try test_wiring.attachBlocks(&self.board, self.guest());
    }

    fn deinit(self: *Fixture) void {
        self.board.deinit();
        self.store.deinit();
    }

    fn guest(self: *Fixture) Guest {
        return .{ .store = &self.store };
    }
};

test "IWDT RSTIRQS=0 underflow routes to ICU.NMISR and pends SCB.ICSR.NMIPENDSET" {
    var fix: Fixture = undefined;
    try fix.init();
    defer fix.deinit();

    // Auto-start IWDT with TOPS=128, CKS=/1, RSTIRQS=0 (NMI), window open.
    const word: u32 = 0xFFFF_F001 & ~@as(u32, 1 << 1) & ~@as(u32, 0x3 << 2) & ~@as(u32, 0xF << 4) & ~@as(u32, 1 << 12);
    fix.board.heartbeat.applyOptionWord(word);
    fix.board.events.nmi.write(icu.nmi.base + icu.nmi.off.nmier, 4, icu_nmi.bit.iwdt);

    // Advance enough instructions at 1 GHz (default) for 128 counts at 15 kHz (~8.6 ms).
    fix.board.time.base.setRate(1_000_000); // 1 us/insn -> 9000 insns = 9 ms.
    try fix.board.tick(fix.guest(), 9_000);
    try std.testing.expectEqual(@as(u32, 1), fix.board.heartbeat.underflows);
    try std.testing.expect(!fix.reboot.requested);
    try std.testing.expectEqual(icu_nmi.bit.iwdt, fix.board.events.nmi.status & icu_nmi.bit.iwdt);
    const icsr = try fix.guest().readWord(chip.core.memmap.scb.icsr);
    try std.testing.expect((icsr & icu_nmi.icsr_nmipendset) != 0);
}

test "ACMPHS DAC_B loopback drives CMPMON and raises ICU edge event through Board.tick" {
    var fix: Fixture = undefined;
    try fix.init();
    defer fix.deinit();

    // Route ACMPHS0 event (0x08E) to NVIC IRQ 3.
    fix.board.events.write(icu.win_base + 3 * 4, 4, acmphs.eventFor(0));
    // Enable DAC_B ch0 at ~2.0 V (code ~2482 / 4095 * 3300 mV ~= 2000 mV).
    fix.board.analog.write(dac.win_base + dac.off_dadr, 4, 2482);
    fix.board.analog.write(dac.win_base + dac.off_dacr0, 4, dac.field.dacen);
    // Configure ACMPHS0: reference = DAC0 (0x04), rising edge (CEG=01), HCMPON=1.
    fix.board.comparators.write(acmphs.win_base + acmphs.off.cmpsel1, 1, acmphs.ref_sel.dac0);
    fix.board.comparators.setPlusMv(0, 1500);
    fix.board.comparators.write(acmphs.win_base + acmphs.off.cmpctl, 1, acmphs.output.mask.hcmpon | (1 << 3));
    try fix.board.tick(fix.guest(), 10);
    try std.testing.expectEqual(@as(u32, 0), fix.board.comparators.read(acmphs.win_base + acmphs.off.cmpmon, 1));

    // Raise plus input above 2.0 V -> rising edge raises ACMPHS0 event on IELSR[3].
    fix.board.comparators.setPlusMv(0, 2500);
    try fix.board.tick(fix.guest(), 10);
    try std.testing.expectEqual(@as(u32, 1), fix.board.comparators.read(acmphs.win_base + acmphs.off.cmpmon, 1));
    try std.testing.expect((fix.board.events.read(icu.win_base + 3 * 4, 4) & icu.field.ir) != 0);
}

test "LVD rail drop routes PVD1 IRQ/NMI and PVD2 reset to RSTSR0.LVD2RF honoring SYRSTMSK2" {
    var fix: Fixture = undefined;
    try fix.init();
    defer fix.deinit();

    // PVD1 (2.80 V, fall, maskable IRQ -> IELSR[4]).
    fix.board.events.write(icu.win_base + 4 * 4, 4, lvd.regs.event.pvd1);
    fix.board.monitors.write(lvd.at(0, .cr1), 1, @as(u8, @backingInt(lvd.Edge.fall)) | lvd.irq.irqsel);
    fix.board.monitors.write(lvd.at(0, .cmpcr), 1, 0x09);
    fix.board.monitors.write(lvd.at(0, .cmpcr), 1, lvd.compare.enable | 0x09);
    fix.board.monitors.tickFor(20_000);
    fix.board.monitors.write(lvd.at(0, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe | lvd.control.rie);

    // PVD2 (2.80 V, RI=1 reset mode), initially masked by SYRSTMSK2.PVD2.
    fix.board.protection.write(prcr.win_base, 2, prcr.unlockWord(syrstmsk.guard));
    fix.board.causes.masks.write(syrstmsk.win_base + syrstmsk.off.msk2, 1, 0x02);
    fix.board.monitors.write(lvd.at(1, .cmpcr), 1, 0x09);
    fix.board.monitors.write(lvd.at(1, .cmpcr), 1, lvd.compare.enable | 0x09);
    fix.board.monitors.tickFor(20_000);
    fix.board.monitors.write(lvd.at(1, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe | lvd.control.ri | lvd.control.rie);

    power.setRailMv(&fix.board, 2500);
    try fix.board.tick(fix.guest(), 10);
    try std.testing.expect((fix.board.events.read(icu.win_base + 4 * 4, 4) & icu.field.ir) != 0);
    try std.testing.expect(!fix.reboot.requested);

    // Unmask PVD2 reset, recover rail, then drop again -> RSTSR0.LVD2RF + reboot.
    fix.board.causes.masks.write(syrstmsk.win_base + syrstmsk.off.msk2, 1, 0x00);
    // Switch PVD1 to NMI mode (IRQSEL=0) and enable PVD1 in NMIER.
    fix.board.monitors.write(lvd.at(0, .cr1), 1, @as(u8, @backingInt(lvd.Edge.fall)));
    fix.board.events.nmi.write(icu.nmi.base + icu.nmi.off.nmier, 4, icu_nmi.bit.pvd1);
    power.setRailMv(&fix.board, 3300);
    power.setRailMv(&fix.board, 2500);
    try fix.board.tick(fix.guest(), 10);
    try std.testing.expect(fix.reboot.requested);
    try std.testing.expect(fix.board.causes.latchedRstsr0(reset.cause.lvd2rf));
    try std.testing.expectEqual(icu_nmi.bit.pvd1, fix.board.events.nmi.status & icu_nmi.bit.pvd1);
    const icsr = try fix.guest().readWord(chip.core.memmap.scb.icsr);
    try std.testing.expect((icsr & icu_nmi.icsr_nmipendset) != 0);
}

test "LPM WFI enters Software Standby and honors WUPEN0/1, then Deep Standby latches DPSIFR and DPSRSTF" {
    var fix: Fixture = undefined;
    try fix.init();
    defer fix.deinit();

    // Unlock PRC1 and select Software Standby (LPMD = 0x5) + SCB.SCR.SLEEPDEEP = 1.
    fix.board.protection.write(prcr.win_base, 2, prcr.unlockWord(lpm.guard));
    fix.board.low_power.write(lpm.slots[lpm.index.lpscr].address, 1, 0x5);
    try fix.guest().writeWord(lpm.scb_scr_addr, lpm.scb_scr_sleepdeep);

    // Route ULPT0 underflow (0x080) to IELSR[5].
    fix.board.events.write(icu.win_base + 5 * 4, 4, ulpt.event.underflow);

    // Enter Software Standby via WFI without WUPEN1.ULPT0U -> event is suppressed.
    power.syncLowPower(&fix.board, true, fix.guest());
    try std.testing.expect(fix.board.low_power.inSoftwareStandby());
    try fix.board.raise(fix.guest(), ulpt.event.underflow);
    try std.testing.expect(fix.board.low_power.inSoftwareStandby());
    try std.testing.expectEqual(@as(u32, 0), fix.board.events.read(icu.win_base + 5 * 4, 4) & icu.field.ir);

    // Enable WUPEN1.ULPT0U (bit 8) -> event cancels Software Standby and reaches ICU.
    fix.board.events.nmi.write(icu.nmi.base + icu.nmi.off.wupen1, 4, @as(u32, 1) << 8);
    try fix.board.raise(fix.guest(), ulpt.event.underflow);
    try std.testing.expect(!fix.board.low_power.inLowPower());
    try std.testing.expect((fix.board.events.read(icu.win_base + 5 * 4, 4) & icu.field.ir) != 0);

    // Enter Deep Software Standby 1 (LPMD = 0x8) with DPSIER3.DULPT0IE (0x04).
    fix.board.low_power.write(lpm.slots[lpm.index.lpscr].address, 1, 0x8);
    fix.board.standby_cancel.write(lpm.dps.base + 3 * lpm.dps.stride, 1, lpm.wake.dps3.ulpt0);
    power.syncLowPower(&fix.board, true, fix.guest());
    try std.testing.expect(fix.board.low_power.inDeepStandby());

    // Unenabled IRQ0 does not wake Deep Standby.
    try fix.board.raise(fix.guest(), lpm.wake.event_id.irq0);
    try std.testing.expect(fix.board.low_power.inDeepStandby());
    try std.testing.expect(!fix.reboot.requested);

    // Enabled ULPT0 cancels Deep Standby via warm reset with DPSIFR3 + RSTSR0.DPSRSTF.
    try fix.board.raise(fix.guest(), ulpt.event.underflow);
    try std.testing.expect(!fix.board.low_power.inLowPower());
    try std.testing.expect(fix.reboot.requested);
    try std.testing.expectEqual(lpm.wake.dps3.ulpt0, fix.board.standby_cancel.flagByte(3));
    try std.testing.expect(fix.board.causes.latchedRstsr0(reset.cause.dpsrstf));
}

test "WDT and IWDT freeze in Sleep when SLCSTP=1 and resume when waking" {
    var fix: Fixture = undefined;
    try fix.init();
    defer fix.deinit();

    // Configure WDT with SLCSTP=1, TOPS=1024, CKS=/4, open window, and arm it.
    fix.board.watchdog.write(wdt.win_base + wdt.off.wdtcr, 2, wdt.controlWord(0, 1, 3, 3));
    fix.board.watchdog.write(wdt.win_base + wdt.off.wdtcstpr, 1, wdt.count_stop.slcstp);
    fix.board.watchdog.write(wdt.win_base + wdt.off.wdtrr, 1, wdt.refresh.first);
    fix.board.watchdog.write(wdt.win_base + wdt.off.wdtrr, 1, wdt.refresh.second);

    // Configure IWDT with SLCSTP=1, TOPS=128, CKS=/1, auto-start.
    const word: u32 = 0xFFFF_FFFF & ~@as(u32, 1 << 1) & ~@as(u32, 0x3 << 2) & ~@as(u32, 0xF << 4);
    fix.board.heartbeat.applyOptionWord(word);
    try std.testing.expect(fix.board.heartbeat.stopsInLowPower());

    const wdt_before = fix.board.watchdog.counter;
    const iwdt_before = fix.board.heartbeat.counter;
    fix.board.time.base.setRate(1_000_000);

    // Enter Sleep (SLEEPDEEP=0) via WFI -> both counters freeze (50 ms window).
    power.syncLowPower(&fix.board, true, fix.guest());
    try std.testing.expect(fix.board.low_power.inSleep());
    try fix.board.tick(fix.guest(), 50_000);
    try std.testing.expectEqual(wdt_before, fix.board.watchdog.counter);
    try std.testing.expectEqual(iwdt_before, fix.board.heartbeat.counter);

    // Wake -> both counters resume counting down over 50 ms (WDT ~40 Hz, IWDT 15 kHz).
    power.syncLowPower(&fix.board, false, fix.guest());
    fix.board.time.base.setRate(1_000_000);
    try fix.board.tick(fix.guest(), 50_000);
    try std.testing.expect(fix.board.watchdog.counter < wdt_before);
    try std.testing.expect(fix.board.heartbeat.counter < iwdt_before);
}
