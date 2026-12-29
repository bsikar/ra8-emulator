//! SYRSTMSK0/1/2: which reset sources the part is still allowed to act on.
//!
//! Twelve reset sources each have a mask bit across three bytes in SYSC (HUM
//! Ch 6.2.6-6.2.8 p 262-263). A set bit DISABLES that reset, so a firmware
//! that masks the bus-error reset keeps running through a bus fault that
//! would otherwise reboot it. The group sits behind PRCR.PRC5, the same
//! protect register the clock tree and the voltage monitors sit behind.
//!
//! TWO OF THE BITS CANNOT BE REWRITTEN WHILE THEIR WATCHDOG RUNS. HUM Ch
//! 6.2.6 p 263 says IWDTMASK cannot be rewritten while the independent
//! watchdog is running, and WDT0MASK cannot be rewritten while the CPU0
//! watchdog is running; the hardware SILENTLY IGNORES such a write.
//! ra8_hal/reset.zig carries the same warning over ra8_reset_set_source_mask and
//! tells the caller to mask those sources before starting their watchdogs.
//!
//! A model that takes those writes anyway is wrong in the direction that
//! hides the bug: the firmware reads its mask back, sees what it asked for,
//! and believes it has disarmed a watchdog reset it has not disarmed. So the
//! write is dropped, the OTHER bits in the same store still land (silicon
//! ignores the one bit, not the byte), and the run says how many times it
//! happened. Neither refused nor flagged, since silicon does neither: the
//! cut the DOTF reversed-pair and OCTACLK early-release slices took.
const std = @import("std");

const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// The three reset mask bytes plus TEMPRCR and TEMPRLR, on a 4-byte pitch
/// inside SYSC (HUM Ch 6.2.6-6.2.10 p 262-265).
pub const win_base: u32 = 0x4001_EAD0;
pub const win_span: u32 = 0x14;

pub const off = struct {
    pub const msk0: u32 = 0x0;
    pub const msk1: u32 = 0x4;
    pub const msk2: u32 = 0x8;
    pub const temprcr: u32 = 0xC;
    pub const temprlr: u32 = 0x10;
};

/// TEMPRCR bits (HUM Ch 6.2.9 p 264).
const temprcr = struct {
    const tempren: u8 = 0x01;
    const tsnen: u8 = 0x02;
    const cmpen: u8 = 0x04;
    const tsnkeep: u8 = 0x08;
    pub const all: u8 = tempren | tsnen | cmpen | tsnkeep;
};

/// TEMPRLR bits (HUM Ch 6.2.10 p 265). Resets locked (bit 0 = 1).
const temprlr = struct {
    pub const lock: u8 = 0x01;
};

/// SYRSTMSK0. A set bit disables that reset.
const msk0 = struct {
    pub const iwdt: u8 = 0x01;
    pub const wdt0: u8 = 0x02;
    pub const sw: u8 = 0x04;
    pub const clu0: u8 = 0x10;
    const lm0: u8 = 0x20;
    const cm: u8 = 0x40;
    pub const bus: u8 = 0x80;
};

/// SYRSTMSK1, the CPU1 side.
const msk1 = struct {
    const wdt1: u8 = 0x02;
    const clu1: u8 = 0x10;
    pub const lm1: u8 = 0x20;
};

/// SYRSTMSK2, the two voltage monitors.
const msk2 = struct {
    const pvd1: u8 = 0x01;
    const pvd2: u8 = 0x02;
};

/// PRCR.PRC5 guards the whole reset-control group.
pub const guard: u16 = prcr.group.rst;

/// The three mask bytes and what the firmware got wrong reaching them.
pub const Mask = struct {
    /// The board's own protection model, not a copy of it.
    protection: *const prcr.Prcr,
    /// The two watchdogs' own armed flags, so the write-while-running rule
    /// reads live state rather than a copy that can go stale.
    watchdog_armed: *const bool,
    heartbeat_armed: *const bool,

    m0: u8 = 0,
    m1: u8 = 0,
    m2: u8 = 0,
    /// TEMPRCR (0x4001_EADC): temperature monitor reset control.
    temp_ctrl: u8 = 0,
    /// TEMPRLR (0x4001_EAE0): write-lock over TEMPRCR; resets locked (1).
    temp_lock: u8 = temprlr.lock,
    /// TEMPRLR accepts at most two writes per reset (HUM Ch 6.2.10 p 265).
    temp_lock_writes: u8 = 0,

    /// Stores discarded whole because PRC5 was shut.
    dropped_locked: u32 = 0,
    /// IWDTMASK bits a store tried to change while the IWDT was running.
    ignored_iwdt: u32 = 0,
    /// WDT0MASK bits a store tried to change while the CPU0 WDT was running.
    ignored_wdt0: u32 = 0,

    pub fn init(
        protection: *const prcr.Prcr,
        watchdog_armed: *const bool,
        heartbeat_armed: *const bool,
    ) Mask {
        return .{
            .protection = protection,
            .watchdog_armed = watchdog_armed,
            .heartbeat_armed = heartbeat_armed,
        };
    }

    /// A run that never masked anything and never got a store wrong stays
    /// out of the end-of-run report.
    pub fn quiet(self: *const Mask) bool {
        return self.m0 == 0 and self.m1 == 0 and self.m2 == 0 and
            self.dropped_locked == 0 and self.ignored_iwdt == 0 and
            self.ignored_wdt0 == 0;
    }

    /// Whether the reset named by `bit` in SYRSTMSK0 is currently disabled.
    fn disabled0(self: *const Mask, bit: u8) bool {
        return self.m0 & bit != 0;
    }

    /// Whether voltage monitor 1 reset is masked in SYRSTMSK2.
    pub fn pvd1Masked(self: *const Mask) bool {
        return self.m2 & msk2.pvd1 != 0;
    }

    /// Whether voltage monitor 2 reset is masked in SYRSTMSK2.
    pub fn pvd2Masked(self: *const Mask) bool {
        return self.m2 & msk2.pvd2 != 0;
    }

    pub fn read(self: *const Mask, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_span) return 0;
        return switch (address - win_base) {
            off.msk0 => self.m0,
            off.msk1 => self.m1,
            off.msk2 => self.m2,
            off.temprcr => self.temp_ctrl,
            off.temprlr => self.temp_lock,
            else => 0,
        };
    }

    pub fn write(self: *Mask, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_span) return;
        // PRC5 shut means the store is discarded with no fault and no status
        // bit. Counting it is the only way the run can say so.
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +|= 1;
            return;
        }
        const byte: u8 = @truncate(value);
        switch (address - win_base) {
            off.msk0 => self.m0 = self.frozen(byte),
            off.msk1 => self.m1 = byte,
            off.msk2 => self.m2 = byte,
            off.temprcr => self.writeTempCtrl(byte),
            off.temprlr => self.writeTempLock(byte),
            else => {},
        }
    }

    fn writeTempCtrl(self: *Mask, byte: u8) void {
        if (self.temp_lock & temprlr.lock != 0) return;
        self.temp_ctrl = byte & temprcr.all;
    }

    fn writeTempLock(self: *Mask, byte: u8) void {
        if (self.temp_lock_writes >= 2) return;
        self.temp_lock = byte & temprlr.lock;
        self.temp_lock_writes += 1;
    }

    /// SYRSTMSK0 with the two watchdog bits held at what they already are
    /// whenever their watchdog is running. The rest of the byte still lands.
    fn frozen(self: *Mask, byte: u8) u8 {
        var out = byte;
        if (self.heartbeat_armed.* and (byte & msk0.iwdt) != (self.m0 & msk0.iwdt)) {
            self.ignored_iwdt +|= 1;
            out = (out & ~msk0.iwdt) | (self.m0 & msk0.iwdt);
        }
        if (self.watchdog_armed.* and (byte & msk0.wdt0) != (self.m0 & msk0.wdt0)) {
            self.ignored_wdt0 +|= 1;
            out = (out & ~msk0.wdt0) | (self.m0 & msk0.wdt0);
        }
        return out;
    }

    pub fn block(self: *Mask) periph.Block {
        return .{
            .name = "SYSC-SYRSTMSK",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Mask = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Mask = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const syrstmsk = @This();

const test_prcr = chip_root.periph.prcr;

const a0 = syrstmsk.win_base + syrstmsk.off.msk0;

const a1 = syrstmsk.win_base + syrstmsk.off.msk1;

const a2 = syrstmsk.win_base + syrstmsk.off.msk2;

const Fixture = struct {
    protection: test_prcr.Prcr,
    wdt: bool,
    iwdt: bool,
    mask: syrstmsk.Mask,

    fn unlock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(syrstmsk.guard));
    }
};

fn fixture(f: *Fixture) void {
    f.protection = test_prcr.Prcr.init();
    f.wdt = false;
    f.iwdt = false;
    f.mask = syrstmsk.Mask.init(&f.protection, &f.wdt, &f.iwdt);
}

test "a reset board masks nothing and stays quiet" {
    var f: Fixture = undefined;
    fixture(&f);
    try std.testing.expectEqual(@as(u32, 0), f.mask.read(a0, 1));
    try std.testing.expect(f.mask.quiet());
}

test "PRC5 shut discards the store whole" {
    var f: Fixture = undefined;
    fixture(&f);
    f.mask.write(a0, 1, syrstmsk.msk0.bus);
    try std.testing.expectEqual(@as(u32, 0), f.mask.read(a0, 1));
    try std.testing.expectEqual(@as(u32, 1), f.mask.dropped_locked);
    try std.testing.expect(!f.mask.quiet());
}

test "PRC5 open lets all three bytes through" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.mask.write(a0, 1, syrstmsk.msk0.bus | syrstmsk.msk0.cm);
    f.mask.write(a1, 1, syrstmsk.msk1.clu1);
    f.mask.write(a2, 1, syrstmsk.msk2.pvd2);
    try std.testing.expectEqual(
        @as(u32, syrstmsk.msk0.bus | syrstmsk.msk0.cm),
        f.mask.read(a0, 1),
    );
    try std.testing.expectEqual(@as(u32, syrstmsk.msk1.clu1), f.mask.read(a1, 1));
    try std.testing.expectEqual(@as(u32, syrstmsk.msk2.pvd2), f.mask.read(a2, 1));
    try std.testing.expect(!f.mask.pvd1Masked());
    try std.testing.expect(f.mask.pvd2Masked());
    try std.testing.expectEqual(@as(u32, 0), f.mask.dropped_locked);
}

test "IWDTMASK can be set before the watchdog is armed" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.mask.write(a0, 1, syrstmsk.msk0.iwdt);
    try std.testing.expect(f.mask.disabled0(syrstmsk.msk0.iwdt));
    try std.testing.expectEqual(@as(u32, 0), f.mask.ignored_iwdt);
}

test "IWDTMASK freezes while the independent watchdog runs" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.iwdt = true;
    f.mask.write(a0, 1, syrstmsk.msk0.iwdt);
    try std.testing.expect(!f.mask.disabled0(syrstmsk.msk0.iwdt));
    try std.testing.expectEqual(@as(u32, 1), f.mask.ignored_iwdt);
    try std.testing.expect(!f.mask.quiet());
}

test "WDT0MASK freezes while the CPU0 watchdog runs" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.wdt = true;
    f.mask.write(a0, 1, syrstmsk.msk0.wdt0);
    try std.testing.expect(!f.mask.disabled0(syrstmsk.msk0.wdt0));
    try std.testing.expectEqual(@as(u32, 1), f.mask.ignored_wdt0);
}

test "the rest of the byte still lands while a watchdog bit is frozen" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.wdt = true;
    f.mask.write(a0, 1, syrstmsk.msk0.wdt0 | syrstmsk.msk0.bus);
    // Silicon ignores the one bit, not the whole store.
    try std.testing.expect(!f.mask.disabled0(syrstmsk.msk0.wdt0));
    try std.testing.expect(f.mask.disabled0(syrstmsk.msk0.bus));
}

test "a masked watchdog bit that is already set is not counted again" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.mask.write(a0, 1, syrstmsk.msk0.wdt0);
    f.wdt = true;
    // The store asks for the value the bit already holds: nothing to ignore.
    f.mask.write(a0, 1, syrstmsk.msk0.wdt0 | syrstmsk.msk0.lm0);
    try std.testing.expectEqual(@as(u32, 0), f.mask.ignored_wdt0);
    try std.testing.expect(f.mask.disabled0(syrstmsk.msk0.lm0));
}

test "clearing a frozen mask bit is ignored too" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.mask.write(a0, 1, syrstmsk.msk0.iwdt);
    f.iwdt = true;
    f.mask.write(a0, 1, 0);
    try std.testing.expect(f.mask.disabled0(syrstmsk.msk0.iwdt));
    try std.testing.expectEqual(@as(u32, 1), f.mask.ignored_iwdt);
}

test "SYRSTMSK1 and SYRSTMSK2 never freeze" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    f.wdt = true;
    f.iwdt = true;
    f.mask.write(a1, 1, syrstmsk.msk1.wdt1);
    f.mask.write(a2, 1, syrstmsk.msk2.pvd1);
    try std.testing.expectEqual(@as(u32, syrstmsk.msk1.wdt1), f.mask.read(a1, 1));
    try std.testing.expectEqual(@as(u32, syrstmsk.msk2.pvd1), f.mask.read(a2, 1));
    try std.testing.expect(f.mask.pvd1Masked());
}

test "TEMPRCR and TEMPRLR enforce PRC5 and lock gating" {
    const a_cr = syrstmsk.win_base + syrstmsk.off.temprcr;
    const a_lr = syrstmsk.win_base + syrstmsk.off.temprlr;
    var f: Fixture = undefined;
    fixture(&f);

    try std.testing.expectEqual(@as(u32, 0), f.mask.read(a_cr, 1));
    try std.testing.expectEqual(@as(u32, syrstmsk.temprlr.lock), f.mask.read(a_lr, 1));

    // PRC5 shut drops writes to both TEMPRLR and TEMPRCR.
    f.mask.write(a_lr, 1, 0);
    f.mask.write(a_cr, 1, syrstmsk.temprcr.tsnkeep);
    try std.testing.expectEqual(@as(u32, syrstmsk.temprlr.lock), f.mask.read(a_lr, 1));
    try std.testing.expectEqual(@as(u32, 0), f.mask.read(a_cr, 1));
    try std.testing.expectEqual(@as(u32, 2), f.mask.dropped_locked);

    // With PRC5 open, TEMPRCR stays locked while TEMPRLR.LOCK is 1.
    f.unlock();
    f.mask.write(a_cr, 1, syrstmsk.temprcr.tsnkeep);
    try std.testing.expectEqual(@as(u32, 0), f.mask.read(a_cr, 1));

    // Unlock TEMPRLR (write 1), latch TSNKEEP in TEMPRCR, then relock TEMPRLR (write 2).
    f.mask.write(a_lr, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), f.mask.read(a_lr, 1));
    f.mask.write(a_cr, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, syrstmsk.temprcr.all), f.mask.read(a_cr, 1));
    f.mask.write(a_cr, 1, syrstmsk.temprcr.tsnkeep);
    try std.testing.expectEqual(@as(u32, syrstmsk.temprcr.tsnkeep), f.mask.read(a_cr, 1));
    f.mask.write(a_lr, 1, syrstmsk.temprlr.lock);
    try std.testing.expectEqual(@as(u32, syrstmsk.temprlr.lock), f.mask.read(a_lr, 1));

    // After two writes per reset, TEMPRLR ignores further unlocks and TEMPRCR stays latched.
    f.mask.write(a_lr, 1, 0);
    try std.testing.expectEqual(@as(u32, syrstmsk.temprlr.lock), f.mask.read(a_lr, 1));
    f.mask.write(a_cr, 1, 0);
    try std.testing.expectEqual(@as(u32, syrstmsk.temprcr.tsnkeep), f.mask.read(a_cr, 1));
}

test "syrstmsk guards width zero and out-of-window addresses without flipping quiet" {
    var f: Fixture = undefined;
    fixture(&f);
    f.mask.write(a0, 0, syrstmsk.msk0.bus);
    f.mask.write(syrstmsk.win_base - 4, 1, syrstmsk.msk0.bus);
    f.mask.write(syrstmsk.win_base + syrstmsk.win_span, 1, syrstmsk.msk0.bus);
    try std.testing.expect(f.mask.quiet());
    try std.testing.expectEqual(@as(u32, 0), f.mask.dropped_locked);

    f.unlock();
    f.mask.write(a0, 0, syrstmsk.msk0.bus);
    try std.testing.expect(f.mask.quiet());
    f.mask.write(a0, 1, syrstmsk.msk0.bus);
    try std.testing.expectEqual(@as(u32, 0), f.mask.read(a0, 0));
    try std.testing.expectEqual(@as(u32, 0), f.mask.read(syrstmsk.win_base - 4, 1));
}

test "syrstmsk block exposes peekFn and enforces TEMPRLR two-write limit" {
    var f: Fixture = undefined;
    fixture(&f);
    f.unlock();
    const blk = f.mask.block();
    const peek = blk.peekFn orelse return error.MissingPeek;
    const ctrl_addr = syrstmsk.win_base + syrstmsk.off.temprcr;
    const lock_addr = syrstmsk.win_base + syrstmsk.off.temprlr;

    // Locked at reset: TEMPRCR write ignored; unlock (write 1), configure, relock (write 2), then frozen.
    blk.writeFn(blk.context, ctrl_addr, 1, syrstmsk.temprcr.all);
    try std.testing.expectEqual(@as(u32, 0), peek(blk.context, ctrl_addr, 1));
    blk.writeFn(blk.context, lock_addr, 1, 0);
    blk.writeFn(blk.context, ctrl_addr, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, syrstmsk.temprcr.all), peek(blk.context, ctrl_addr, 1));
    blk.writeFn(blk.context, lock_addr, 1, syrstmsk.temprlr.lock);
    blk.writeFn(blk.context, lock_addr, 1, 0); // 3rd write ignored
    try std.testing.expectEqual(@as(u32, syrstmsk.temprlr.lock), peek(blk.context, lock_addr, 1));
}

test "syrstmsk saturates dropped_locked, ignored_iwdt, and ignored_wdt0 near maxInt" {
    var f: Fixture = undefined;
    fixture(&f);
    f.mask.dropped_locked = std.math.maxInt(u32);
    f.mask.write(a0, 1, syrstmsk.msk0.bus);
    try std.testing.expectEqual(std.math.maxInt(u32), f.mask.dropped_locked);

    f.unlock();
    f.iwdt = true;
    f.wdt = true;
    f.mask.ignored_iwdt = std.math.maxInt(u32);
    f.mask.ignored_wdt0 = std.math.maxInt(u32);
    f.mask.write(a0, 1, syrstmsk.msk0.iwdt | syrstmsk.msk0.wdt0);
    try std.testing.expectEqual(std.math.maxInt(u32), f.mask.ignored_iwdt);
    try std.testing.expectEqual(std.math.maxInt(u32), f.mask.ignored_wdt0);
    try std.testing.expect(!f.mask.quiet());
}
