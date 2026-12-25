//! VSCR core voltage scaling register (0x4001_E014, 32b, PRCR.PRC0, HUM Ch 11.2.43).
//!
//! Fields: VSCM (b0), VSCMTSF (b4, read-only transition flag).
//! Writes to VSCMTSF are ignored and counted; transitions complete immediately
//! so VSCMTSF reads 0. Return path to high-voltage mode and brown-out physics
//! are not modelled.
const std = @import("std");

const lanes = @import("lanes.zig");
const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// PRCR protection group guarding VSCR (group 0, CGC).
pub const guard: u16 = prcr.group.cgc;

pub const win_base: u32 = 0x4001_E014;
pub const win_span: u32 = 4;

pub const bit = struct {
    /// VSCM: 1 selects the not-high-voltage range.
    pub const vscm: u32 = 1 << 0;
    /// VSCMTSF: set by hardware while the transition is in flight.
    const vscmtsf: u32 = 1 << 4;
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
        if (address < win_base or address >= win_base + win_span) return 0;
        return lanes.part(self.word(), address - win_base, width);
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        if (address < win_base or address >= win_base + win_span) return;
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

test "out-of-window VSCR accesses return zero and leave state quiet" {
    var fix: Fixture = undefined;
    fix.init();
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base - 1, 1));
    try std.testing.expectEqual(@as(u32, 0), fix.unit.read(vscr.win_base + vscr.win_span, 1));
    fix.unit.write(vscr.win_base - 1, 1, vscr.bit.vscm);
    fix.unit.write(vscr.win_base + vscr.win_span, 1, vscr.bit.vscm);
    try std.testing.expect(fix.unit.quiet());
}
