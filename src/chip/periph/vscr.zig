//! VSCR: the core voltage scaling register, where the transition flag is the
//! hardware's to set and never the firmware's.
//!
//! The last address in the EIL corpus nothing modelled: 26 of the 36 images
//! write 0x4001_E014 with 1 and then read it back, and every one of those
//! accesses fell through to the anonymous shadow. It is step 2 of
//! ra8_cgc.c's bring-up, and its own file header says why the step exists:
//! "Drop the core voltage to not high voltage range (R_SYSTEM->VSCR.VSCM = 1)
//! and wait for VSCMTSF to clear. Required before lifting PLL above its boot
//! rate", because without it "the PLL writes succeed but the chip browns out
//! as soon as CPUCLK0 lifts past the high-voltage threshold".
//!
//!   VSCR (0x4001_E014, 32b)  VSCM bit 0, VSCMTSF bit 4 (read-only)
//!
//! Offset and bits are from libs/ra8_hal/inc/ra8_system_regs.h on zig/dev,
//! which cites HUM Ch 11.2.43 p 477 alongside FSP bsp_clocks.c.
//!
//! TWO THINGS A SHADOW CELL GETS WRONG.
//!
//! VSCMTSF is read-only: silicon raises it while the voltage transition is in
//! flight and lowers it when the transition lands, and a store never touches
//! it. A shadow cell takes whatever is written, so firmware that writes the
//! whole register with bit 4 set reads that bit back forever, and
//! ra8_hw_wait_flag_clear32 spins out its whole budget waiting for a flag
//! nothing will ever clear. The emulator would report a timeout the bench
//! does not have. Here the bit is never stored, and a store that named it is
//! counted so the report can say the firmware tried.
//!
//! And the transition itself has no duration in this model, so VSCMTSF reads
//! zero: by the time the driver looks, the voltage has already moved. That is
//! the honest answer for an emulator with no wall clock, and it is what makes
//! the driver's wait loop finish on its first read rather than on the shadow
//! cell's alternating poll answer.
//!
//! DELIBERATELY NOT MODELLED. Whether VSCM can be cleared again to climb back
//! into the high-voltage range: the tree only ever writes 1 and documents the
//! bit as "write 1 to enter not-high-voltage mode", so the bit is latched both
//! ways here and nothing in this file claims the return path is real. No
//! voltage, no timing and no brown-out: the run records which range was
//! selected, not what the core would have survived.
const std = @import("std");

const lanes = @import("lanes.zig");
const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// The group this sits behind. ra8_cgc.c reaches VSCR only from
/// internal_cgc_init_protected, and internal_set_vscr_not_high_v states the
/// precondition outright: the caller has unlocked PRCR group 0.
pub const guard: u16 = prcr.group.cgc;

pub const win_base: u32 = 0x4001_E014;
pub const win_span: u32 = 4;

pub const bit = struct {
    /// VSCM: 1 selects the not-high-voltage range.
    pub const vscm: u32 = 1 << 0;
    /// VSCMTSF: set by hardware while the transition is in flight.
    pub const vscmtsf: u32 = 1 << 4;
};

/// Which core voltage range VSCM selects.
pub const Range = enum {
    high_voltage,
    not_high_voltage,

    pub fn name(self: Range) []const u8 {
        return switch (self) {
            .high_voltage => "high voltage",
            .not_high_voltage => "not high voltage",
        };
    }
};

pub const Unit = struct {
    protection: *const prcr.Prcr,
    vscm: bool = false,
    /// Stores that landed.
    stores: u32 = 0,
    /// Stores dropped because PRCR.PRC0 was locked.
    dropped_locked: u32 = 0,
    /// Stores that named VSCMTSF, which hardware alone owns.
    flag_writes: u32 = 0,
    /// Range changes, so a run that scaled back and forth is visible.
    transitions: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Unit {
        return .{ .protection = protection };
    }

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.dropped_locked == 0 and self.flag_writes == 0;
    }

    pub fn range(self: *const Unit) Range {
        return if (self.vscm) .not_high_voltage else .high_voltage;
    }

    /// The word a load is served from: VSCM as written, VSCMTSF clear because
    /// the transition has already landed.
    fn word(self: *const Unit) u32 {
        return if (self.vscm) bit.vscm else 0;
    }

    pub fn read(self: *Unit, address: u32, width: u3) u32 {
        return lanes.part(self.word(), address - win_base, width);
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +%= 1;
            return;
        }
        const merged = lanes.merge(self.word(), address - win_base, width, value);
        if (merged & bit.vscmtsf != 0) self.flag_writes +%= 1;
        const wanted = merged & bit.vscm != 0;
        if (wanted != self.vscm) self.transitions +%= 1;
        self.vscm = wanted;
        self.stores +%= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "VSCR",
            .base = win_base,
            .size = win_span,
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

const vscr = @This();

const test_prcr = chip_root.periph.prcr;

const Fixture = struct {
    protection: test_prcr.Prcr,
    unit: vscr.Unit,

    fn init(self: *Fixture) void {
        self.protection = test_prcr.Prcr.init();
        self.unit = vscr.Unit.init(&self.protection);
    }

    fn unlock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(vscr.guard));
    }

    fn relock(self: *Fixture) void {
        self.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(0));
    }
};

test "the core starts in the high voltage range and says nothing" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expect(fix.unit.quiet());
    try std.testing.expectEqual(vscr.Range.high_voltage, fix.unit.range());
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base, 4));
}

test "a store with PRC0 locked is dropped and counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
    try std.testing.expectEqual(@as(u32, 0), fix.unit.stores);
    try std.testing.expectEqual(vscr.Range.high_voltage, fix.unit.range());
}

test "the bring-up drop lands once PRC0 is open" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(vscr.Range.not_high_voltage, fix.unit.range());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.stores);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.transitions);
}

test "VSCMTSF reads clear the moment the driver looks" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    const word = fix.unit.read(vscr.win_base, 4);
    try std.testing.expectEqual(@as(u32, vscr.bit.vscm), word);
    try std.testing.expectEqual(@as(u32, 0), word & vscr.bit.vscmtsf);
}

test "a store cannot raise VSCMTSF, and the attempt is counted" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm | vscr.bit.vscmtsf);
    try std.testing.expectEqual(@as(u32, vscr.bit.vscm), fix.unit.read(vscr.win_base, 4));
    try std.testing.expectEqual(@as(u32, 1), fix.unit.flag_writes);
    try std.testing.expectEqual(vscr.Range.not_high_voltage, fix.unit.range());
}

test "the wait loop finishes rather than spinning on a stored flag" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm | vscr.bit.vscmtsf);
    var spins: u32 = 0;
    while (fix.unit.read(vscr.win_base, 4) & vscr.bit.vscmtsf != 0) : (spins += 1) {
        if (spins > 8) break;
    }
    try std.testing.expectEqual(@as(u32, 0), spins);
}

test "the bits above VSCM and VSCMTSF are not kept" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, vscr.bit.vscm), fix.unit.read(vscr.win_base, 4));
}

test "clearing VSCM again counts a second transition" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    fix.unit.write(vscr.win_base, 4, 0);
    try std.testing.expectEqual(vscr.Range.high_voltage, fix.unit.range());
    try std.testing.expectEqual(@as(u32, 2), fix.unit.transitions);
    try std.testing.expectEqual(@as(u32, 2), fix.unit.stores);
}

test "writing the same range twice is a store but not a transition" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.transitions);
    try std.testing.expectEqual(@as(u32, 2), fix.unit.stores);
}

test "a byte store merges into the word and a byte load cuts it" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 1, vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.read(vscr.win_base, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base + 1, 1));
    try std.testing.expectEqual(vscr.Range.not_high_voltage, fix.unit.range());
}

test "relocking PRC0 freezes the range" {
    var fix: Fixture = undefined;
    fix.init();
    fix.unlock();
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    fix.relock();
    fix.unit.write(vscr.win_base, 4, 0);
    try std.testing.expectEqual(vscr.Range.not_high_voltage, fix.unit.range());
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
}

test "the group is PRC0, not the low-power one" {
    try std.testing.expectEqual(test_prcr.group.cgc, vscr.guard);
    var fix: Fixture = undefined;
    fix.init();
    fix.protection.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_prcr.group.lpm));
    fix.unit.write(vscr.win_base, 4, vscr.bit.vscm);
    try std.testing.expectEqual(@as(u32, 1), fix.unit.dropped_locked);
}

test "the range names read the way the report prints them" {
    try std.testing.expectEqualStrings("high voltage", vscr.Range.high_voltage.name());
    try std.testing.expectEqualStrings("not high voltage", vscr.Range.not_high_voltage.name());
}

test "one bus window, four bytes wide" {
    var fix: Fixture = undefined;
    fix.init();
    const one = fix.unit.block();
    try std.testing.expectEqual(vscr.win_base, one.base);
    try std.testing.expectEqual(@as(u32, 4), one.size);
}
