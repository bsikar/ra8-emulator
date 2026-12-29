//! Low-power control registers gated by PRCR.PRC1 (HUM Ch 11.2.18-21).
//!
//!   SBYCR   (0x4001_E00C, 8b)  OPE (b6)
//!   DPSBYCR (0x4001_EA00, 8b)  IOKEEP (b6), DCSSMODE (b3:2), b4 reads 1
//!   LPSCR   (0x4001_EA90, 8b)  LPMD (b3:0)
//!   SSCR1   (0x4001_EA98, 8b)  SS2FR (b0), SS2LP (b3:2)
//!
//! Stores with PRC1 clear are silently dropped. On WFI, `updateWait` resolves
//! Sleep, Software Standby, or Deep Software Standby from `SCB.SCR.SLEEPDEEP`
//! and `LPSCR.LPMD`.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// DPSIER/DPSIFR/DPSIEGR, the deep-standby cancel bytes: dps.zig.
pub const dps = @import("dps.zig");
pub const mode = @import("mode.zig");
const periph = @import("../registry.zig");
const prcr = @import("../prcr.zig");
pub const wake = @import("wake.zig");

/// The group these sit behind: PRC1, low-power modes and the VBATT file.
pub const guard: u16 = prcr.group.lpm;

/// SCB.SCR address and SLEEPDEEP bit (Armv8-M System Control Block).
pub const scb_scr_addr: u32 = 0xE000_ED10;
pub const scb_scr_sleepdeep: u32 = 0x4;

/// Current runtime power state entered on WFI and cleared on wake/reset.
pub const ActiveState = enum(u8) {
    running,
    sleep,
    software_standby,
    deep_standby,
};

/// Which register answers where. Four single-byte registers scattered across
/// the SYSC page, so each gets its own bus window rather than one span that
/// would swallow everything between 0x00C and 0xA90.
pub const Slot = struct {
    address: u32,
    name: []const u8,
};

pub const slots = [_]Slot{
    .{ .address = 0x4001_E00C, .name = "SBYCR" },
    .{ .address = 0x4001_EA00, .name = "DPSBYCR" },
    .{ .address = 0x4001_EA90, .name = "LPSCR" },
    .{ .address = 0x4001_EA98, .name = "SSCR1" },
};

pub const index = struct {
    pub const sbycr: usize = 0;
    const dpsbycr: usize = 1;
    pub const lpscr: usize = 2;
    const sscr1: usize = 3;
};

/// Which register an access names, if any. A wider access is answered by the
/// register at its base, the way a word store of a byte register is.
pub fn indexOf(address: u32) ?usize {
    for (&slots, 0..) |one, which| {
        if (one.address == address) return which;
    }
    return null;
}

pub const field = struct {
    /// SBYCR.OPE, bit 6. The rest of SBYCR is not software-writable.
    const ope: u8 = 0x40;
    /// DPSBYCR.IOKEEP, bit 6.
    const iokeep: u8 = 0x40;
    /// DPSBYCR.DCSSMODE, bits 3:2.
    const dcssmode: u8 = 0x0C;
    const dcssmode_shift: u3 = 2;
    /// DPSBYCR bit 4 reads as 1, so it is part of every readback.
    const dpsbycr_read_as_one: u8 = 0x10;
    /// LPSCR.LPMD, bits 3:0.
    pub const lpmd: u8 = 0x0F;
    /// SSCR1.SS2FR, bit 0: fast return from Software Standby.
    const ss2fr: u8 = 0x01;
    /// SSCR1.SS2LP, bits 3:2: the Software Standby low-power setting.
    const ss2lp: u8 = 0x0C;
    const ss2lp_shift: u3 = 2;
};

pub const reset = struct {
    /// OPE = 1, everything else 0 (HUM Ch 11.2.18 p 456).
    pub const sbycr: u8 = 0x40;
    /// Bit 4 reads as 1 plus DCSSMODE = 01b, 128 us soft-start.
    const dpsbycr: u8 = 0x14;
    /// LPMD = 0, System Active.
    pub const lpscr: u8 = 0x00;
    /// SS2FR = 0, SS2LP = 00b, default mode.
    const sscr1: u8 = 0x00;
};

/// The retained control bytes, runtime WFI power state, and entry counters.
pub const Unit = struct {
    protection: *const prcr.Prcr,
    sbycr: u8 = reset.sbycr,
    dpsbycr: u8 = reset.dpsbycr,
    lpscr: u8 = reset.lpscr,
    sscr1: u8 = reset.sscr1,
    active_state: ActiveState = .running,
    /// Stores that landed.
    stores: u32 = 0,
    /// Stores dropped because PRCR.PRC1 was locked.
    dropped_locked: u32 = 0,
    /// Stores asking for DCSSMODE 0, which the HUM marks prohibited.
    prohibited_softstart: u32 = 0,
    /// Stores selecting an LPMD code the HUM does not define.
    undefined_modes: u32 = 0,
    /// Stores selecting a state deeper than Sleep.
    standby_selects: u32 = 0,
    /// WFI entries into Sleep, Software Standby, and Deep Software Standby.
    sleep_entries: u32 = 0,
    standby_entries: u32 = 0,
    deep_standby_entries: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Unit {
        return .{ .protection = protection };
    }

    /// A run that never touched these has nothing to narrate.
    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.dropped_locked == 0;
    }

    /// The state a WFI would ask for, or null when firmware selected a code
    /// the HUM does not define.
    pub fn state(self: *const Unit) ?mode.Mode {
        return mode.modeOf(@truncate(self.lpscr & field.lpmd));
    }

    /// Update runtime low-power state when the CPU enters or leaves WFI.
    /// `sleepdeep` reflects `SCB.SCR.SLEEPDEEP` (bit 2).
    pub fn updateWait(self: *Unit, waiting: bool, sleepdeep: bool) ActiveState {
        if (!waiting) {
            self.active_state = .running;
            return .running;
        }
        if (self.active_state != .running) return self.active_state;
        const target: ActiveState = if (!sleepdeep) .sleep else switch (self.state() orelse .active) {
            .active => .sleep,
            .software_standby => .software_standby,
            .deep_standby_1, .deep_standby_2, .deep_standby_3 => .deep_standby,
        };
        self.active_state = target;
        switch (target) {
            .sleep => self.sleep_entries +|= 1,
            .software_standby => self.standby_entries +|= 1,
            .deep_standby => self.deep_standby_entries +|= 1,
            .running => {},
        }
        return target;
    }

    /// Leave any active low-power state (on wake-up interrupt or reset).
    pub fn exitLowPower(self: *Unit) void {
        self.active_state = .running;
    }

    pub fn inLowPower(self: *const Unit) bool {
        return self.active_state != .running;
    }

    pub fn inSleep(self: *const Unit) bool {
        return self.active_state == .sleep;
    }

    pub fn inSoftwareStandby(self: *const Unit) bool {
        return self.active_state == .software_standby;
    }

    pub fn inDeepStandby(self: *const Unit) bool {
        return self.active_state == .deep_standby;
    }

    /// True while Software Standby or Deep Software Standby has halted
    /// non-standby peripherals.
    pub fn stopsPeripherals(self: *const Unit) bool {
        return self.active_state == .software_standby or self.active_state == .deep_standby;
    }

    /// DCSSMODE as an encoding, prohibited included so the report can say so.
    pub fn softStart(self: *const Unit) mode.SoftStart {
        return mode.softStartOf(@truncate((self.dpsbycr & field.dcssmode) >> field.dcssmode_shift));
    }

    /// SBYCR.OPE: whether bus signal output is kept through standby.
    pub fn busOutputKept(self: *const Unit) bool {
        return self.sbycr & field.ope != 0;
    }

    /// SSCR1.SS2FR: whether a return from Software Standby takes the fast path.
    fn fastReturn(self: *const Unit) bool {
        return self.sscr1 & field.ss2fr != 0;
    }

    /// SSCR1.SS2LP as its two-bit code.
    fn standbyLowPower(self: *const Unit) u2 {
        return @truncate((self.sscr1 & field.ss2lp) >> field.ss2lp_shift);
    }

    /// DPSBYCR.IOKEEP: whether the I/O port state is kept through deep standby.
    pub fn ioKept(self: *const Unit) bool {
        return self.dpsbycr & field.iokeep != 0;
    }

    pub fn read(self: *Unit, address: u32, width: u3) u32 {
        _ = width;
        const which = indexOf(address) orelse return 0;
        return switch (which) {
            index.sbycr => self.sbycr,
            index.dpsbycr => self.dpsbycr,
            index.lpscr => self.lpscr,
            else => self.sscr1,
        };
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        _ = width;
        const which = indexOf(address) orelse return;
        // Protection first: a store nobody unlocked never reaches the byte.
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        const written: u8 = @truncate(value);
        switch (which) {
            index.sbycr => self.sbycr = written & field.ope,
            index.dpsbycr => self.storeDeepStandby(written),
            index.lpscr => self.storeState(written),
            else => self.sscr1 = written & (field.ss2fr | field.ss2lp),
        }
        self.stores +%= 1;
    }

    /// DPSBYCR keeps IOKEEP and DCSSMODE; bit 4 reads back as 1 whatever was
    /// written. DCSSMODE 0 is counted rather than refused: the HUM calls it
    /// prohibited without saying what the hardware does, and inventing a
    /// refusal would be inventing behaviour.
    fn storeDeepStandby(self: *Unit, written: u8) void {
        self.dpsbycr = (written & (field.iokeep | field.dcssmode)) | field.dpsbycr_read_as_one;
        if (self.softStart() == .prohibited) self.prohibited_softstart +%= 1;
    }

    /// LPSCR keeps LPMD. An undefined code is kept and counted for the same
    /// reason: the readback is what firmware wrote, and the report names it.
    fn storeState(self: *Unit, written: u8) void {
        self.lpscr = written & field.lpmd;
        if (self.state()) |selected| {
            if (selected.stopsPeripherals()) self.standby_selects +%= 1;
        } else {
            self.undefined_modes +%= 1;
        }
    }

    /// One bus entry per register.
    pub fn block(self: *Unit, which: usize) periph.Block {
        return .{
            .name = slots[which].name,
            .base = slots[which].address,
            .size = 1,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Unit = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const chip_self = @This();

const test_lpm = @This();

const lpm_mode = chip_self.mode;

const test_prcr = chip_root.periph.prcr;

const Fixture = struct {
    protection: test_prcr.Prcr,
    unit: test_lpm.Unit,

    fn init(self: *Fixture) void {
        self.protection = test_prcr.Prcr.init();
        self.unit = test_lpm.Unit.init(&self.protection);
    }

    /// What ra8_lpm_safe_boot does first: key plus PRC1.
    fn unlock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_lpm.guard));
    }

    fn relock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    }

    fn store(self: *Fixture, which: usize, value: u8) void {
        self.unit.write(test_lpm.slots[which].address, 1, value);
    }

    fn load(self: *Fixture, which: usize) u32 {
        return self.unit.read(test_lpm.slots[which].address, 1);
    }
};

test "the three registers read their cold-reset values before anything runs" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expectEqual(@as(u32, 0x40), fix.load(test_lpm.index.sbycr));
    try std.testing.expectEqual(@as(u32, 0x14), fix.load(test_lpm.index.dpsbycr));
    try std.testing.expectEqual(@as(u32, 0x00), fix.load(test_lpm.index.lpscr));
    try std.testing.expect(fix.unit.quiet());
}

test "a store with PRC1 locked is dropped and counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.store(test_lpm.index.lpscr, 0x5);
    fix.store(test_lpm.index.sbycr, 0x00);
    try std.testing.expectEqual(@as(u32, 0x00), fix.load(test_lpm.index.lpscr));
    try std.testing.expectEqual(@as(u32, 0x40), fix.load(test_lpm.index.sbycr));
    try std.testing.expectEqual(@as(u32, 2), fix.unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.stores);
    try std.testing.expect(!fix.unit.quiet());
}

test "unlocking PRC1 lets the same store land" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.lpscr, 0x5);
    try std.testing.expectEqual(@as(u32, 0x5), fix.load(test_lpm.index.lpscr));
    try std.testing.expectEqual(lpm_mode.Mode.software_standby, fix.unit.state().?);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.dropped_locked);
}

test "relocking PRC1 shuts the window again" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.lpscr, 0x5);
    fix.relock();
    fix.store(test_lpm.index.lpscr, 0x0);
    try std.testing.expectEqual(@as(u32, 0x5), fix.load(test_lpm.index.lpscr));
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
}

test "the reset path's own three writes land and read back" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.lpscr, 0x00);
    fix.store(test_lpm.index.sbycr, 0x40);
    fix.store(test_lpm.index.dpsbycr, 0x14);
    try std.testing.expectEqual(@as(u32, 0x00), fix.load(test_lpm.index.lpscr));
    try std.testing.expectEqual(@as(u32, 0x40), fix.load(test_lpm.index.sbycr));
    try std.testing.expectEqual(@as(u32, 0x14), fix.load(test_lpm.index.dpsbycr));
    try std.testing.expectEqual(lpm_mode.Mode.active, fix.unit.state().?);
    try std.testing.expectEqual(@as(u32, 3), fix.unit.stores);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.standby_selects);
}

test "only OPE is software-writable in SBYCR" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.sbycr, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x40), fix.load(test_lpm.index.sbycr));
    try std.testing.expect(fix.unit.busOutputKept());
    fix.store(test_lpm.index.sbycr, 0x00);
    try std.testing.expectEqual(@as(u32, 0x00), fix.load(test_lpm.index.sbycr));
    try std.testing.expect(!fix.unit.busOutputKept());
}

test "DPSBYCR keeps IOKEEP and DCSSMODE, and bit 4 reads back regardless" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.dpsbycr, 0x00);
    try std.testing.expectEqual(@as(u32, 0x10), fix.load(test_lpm.index.dpsbycr));
    fix.store(test_lpm.index.dpsbycr, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x5C), fix.load(test_lpm.index.dpsbycr));
    try std.testing.expect(fix.unit.ioKept());
    try std.testing.expectEqual(lpm_mode.SoftStart.us_512, fix.unit.softStart());
}

test "DCSSMODE 0 is counted as prohibited rather than refused" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.dpsbycr, 0x40);
    try std.testing.expectEqual(lpm_mode.SoftStart.prohibited, fix.unit.softStart());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.prohibited_softstart);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.stores);
}

test "an undefined LPMD code is kept, counted, and has no state" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.lpscr, 0x7);
    try std.testing.expectEqual(@as(u32, 0x7), fix.load(test_lpm.index.lpscr));
    try std.testing.expect(fix.unit.state() == null);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.undefined_modes);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.standby_selects);
}

test "selecting a state deeper than sleep is counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.lpscr, 0x5);
    fix.store(test_lpm.index.lpscr, 0xA);
    try std.testing.expectEqual(lpm_mode.Mode.deep_standby_3, fix.unit.state().?);
    try std.testing.expectEqual(@as(u32, 2), fix.unit.standby_selects);
}

test "updateWait resolves Sleep, Software Standby, and Deep Software Standby from SLEEPDEEP and LPMD" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();

    // Without SLEEPDEEP, even LPMD=0x5 enters plain Sleep.
    fix.store(test_lpm.index.lpscr, 0x5);
    try std.testing.expectEqual(test_lpm.ActiveState.sleep, fix.unit.updateWait(true, false));
    try std.testing.expect(fix.unit.inSleep());
    try std.testing.expect(!fix.unit.stopsPeripherals());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.sleep_entries);

    // Repeating updateWait(true, ...) while already sleeping does not double-count.
    try std.testing.expectEqual(test_lpm.ActiveState.sleep, fix.unit.updateWait(true, true));
    try std.testing.expectEqual(@as(u32, 1), fix.unit.sleep_entries);

    // Leaving WFI returns to running; next WFI with SLEEPDEEP=1 enters Software Standby.
    try std.testing.expectEqual(test_lpm.ActiveState.running, fix.unit.updateWait(false, true));
    try std.testing.expectEqual(test_lpm.ActiveState.software_standby, fix.unit.updateWait(true, true));
    try std.testing.expect(fix.unit.inSoftwareStandby());
    try std.testing.expect(fix.unit.stopsPeripherals());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.standby_entries);

    // Deep Software Standby (LPMD = 0x8..0xA) with SLEEPDEEP=1.
    fix.unit.exitLowPower();
    fix.store(test_lpm.index.lpscr, 0x9);
    try std.testing.expectEqual(test_lpm.ActiveState.deep_standby, fix.unit.updateWait(true, true));
    try std.testing.expect(fix.unit.inDeepStandby());
    try std.testing.expect(fix.unit.stopsPeripherals());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.deep_standby_entries);
}

test "LPSCR keeps only LPMD" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.store(test_lpm.index.lpscr, 0xF5);
    try std.testing.expectEqual(@as(u32, 0x5), fix.load(test_lpm.index.lpscr));
}

test "each register answers at its own address and nowhere else" {
    try std.testing.expectEqual(test_lpm.index.sbycr, test_lpm.indexOf(0x4001_E00C).?);
    try std.testing.expectEqual(test_lpm.index.dpsbycr, test_lpm.indexOf(0x4001_EA00).?);
    try std.testing.expectEqual(test_lpm.index.lpscr, test_lpm.indexOf(0x4001_EA90).?);
    try std.testing.expectEqual(test_lpm.index.sscr1, test_lpm.indexOf(0x4001_EA98).?);
    try std.testing.expect(test_lpm.indexOf(0x4001_E00D) == null);
    try std.testing.expect(test_lpm.indexOf(0x4001_EA01) == null);
    try std.testing.expect(test_lpm.indexOf(0x4001_EA91) == null);
    try std.testing.expect(test_lpm.indexOf(0x4001_EA99) == null);
}

test "SSCR1 keeps SS2FR and SS2LP and answers behind PRC1" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expectEqual(@as(u32, 0), fix.load(test_lpm.index.sscr1));
    fix.store(test_lpm.index.sscr1, 0x05);
    try std.testing.expectEqual(@as(u32, 0), fix.load(test_lpm.index.sscr1));
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);

    fix.unlock();
    fix.store(test_lpm.index.sscr1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x0D), fix.load(test_lpm.index.sscr1));
    try std.testing.expect(fix.unit.fastReturn());
    try std.testing.expectEqual(@as(u2, 3), fix.unit.standbyLowPower());
}

test {
    _ = dps;
    _ = mode;
    _ = wake;
}
