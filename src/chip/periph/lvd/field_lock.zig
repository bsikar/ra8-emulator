//! PVD field-write gates: FSAMP under a running digital filter (HUM Ch 8.2.4,
//! Ch 8.2.5) and PVDLVL/PVDE write rules on PVDmCMPCR (HUM Ch 8.2.2 p 303).
//!
//! FSAMP can only be modified while DFDIS = 1 (the DFDIS bit standing before
//! the store, not the one the store carries). A read-modify-write that keeps
//! FSAMP unchanged is never a refusal.
//!
//! PVDmCMPCR.PVDLVL can only be modified to a valid HUM Table 8.2 encoding
//! (0x03..0x0F; 0x00 and other reserved encodings are prohibited), can only be
//! changed while PVDE = 0, and must never be changed in the same write as PVDE.
const std = @import("std");

const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

/// Result of validating a candidate store to PVDmCMPCR / PVDnCMPCR.
const CompareVerdict = enum {
    accepted,
    prohibited_level,
    locked_compare,
};

/// The refusals, counted per block.
pub const Locked = struct {
    /// FSAMP changes dropped because the digital filter was still running.
    filters: u32 = 0,
    /// PVDLVL changes dropped because PVDE was set or changed simultaneously.
    levels: u32 = 0,

    pub fn quiet(self: *const Locked) bool {
        return self.filters == 0 and self.levels == 0;
    }

    /// What a store to PVDmCR0 actually lands.
    pub fn filter(self: *Locked, current: u8, value: u8) u8 {
        if (current & regs.control.dfdis != 0) return value;
        if (value & regs.control.fsamp == current & regs.control.fsamp) return value;
        self.filters +%= 1;
        return (value & ~regs.control.fsamp) | (current & regs.control.fsamp);
    }

    /// Validate a store to PVDmCMPCR / PVDnCMPCR (HUM Ch 8.2.2 p 303).
    pub fn compare(self: *Locked, current: u8, value: u8) CompareVerdict {
        const masked = value & (regs.compare.level | regs.compare.enable);
        const cur_lvl = current & regs.compare.level;
        const new_lvl = masked & regs.compare.level;
        const cur_en = current & regs.compare.enable;
        const new_en = masked & regs.compare.enable;
        if (regs.detectVoltage(new_lvl) == null) return .prohibited_level;
        const lvl_changed = new_lvl != cur_lvl;
        const en_changed = new_en != cur_en;
        if (lvl_changed and (en_changed or cur_en != 0)) {
            self.levels +%= 1;
            return .locked_compare;
        }
        return .accepted;
    }
};

const field_lock = @This();

const test_regs = chip_root.periph.lvd.regs;

const div_one: u8 = 0x10;

const div_two: u8 = 0x20;

test "a fresh gate is quiet" {
    const gate = field_lock.Locked{};
    try std.testing.expect(gate.quiet());
    try std.testing.expectEqual(@as(u32, 0), gate.filters);
    try std.testing.expectEqual(@as(u32, 0), gate.levels);
}

test "FSAMP lands while DFDIS is set" {
    var gate = field_lock.Locked{};
    const landed = gate.filter(test_regs.control.dfdis, test_regs.control.dfdis | div_two);
    try std.testing.expectEqual(test_regs.control.dfdis | div_two, landed);
    try std.testing.expectEqual(@as(u32, 0), gate.filters);
}

test "FSAMP is held while the filter runs, and the other bits still land" {
    var gate = field_lock.Locked{};
    const landed = gate.filter(div_one, div_two | test_regs.control.rie);
    try std.testing.expectEqual(div_one | test_regs.control.rie, landed);
    try std.testing.expectEqual(@as(u32, 1), gate.filters);
    try std.testing.expect(!gate.quiet());
}

test "a read-modify-write that carries FSAMP along is not a violation" {
    var gate = field_lock.Locked{};
    const landed = gate.filter(div_one, div_one | test_regs.control.dfdis);
    try std.testing.expectEqual(div_one | test_regs.control.dfdis, landed);
    try std.testing.expectEqual(@as(u32, 0), gate.filters);
}

test "the gate reads the DFDIS standing before the store, not the one it carries" {
    var gate = field_lock.Locked{};
    const landed = gate.filter(div_one, div_two | test_regs.control.dfdis);
    try std.testing.expectEqual(div_one | test_regs.control.dfdis, landed);
    try std.testing.expectEqual(@as(u32, 1), gate.filters);
}

test "PVDLVL rejects prohibited 0x00 and reserved encodings" {
    var gate = field_lock.Locked{};
    try std.testing.expectEqual(field_lock.CompareVerdict.prohibited_level, gate.compare(0x0B, 0x00));
    try std.testing.expectEqual(field_lock.CompareVerdict.prohibited_level, gate.compare(0x0B, 0x02));
    try std.testing.expectEqual(field_lock.CompareVerdict.prohibited_level, gate.compare(0x0B, 0x1F));
    try std.testing.expectEqual(@as(u32, 0), gate.levels);
}

test "PVDLVL rejects simultaneous PVDLVL+PVDE writes and changes while PVDE is set" {
    var gate = field_lock.Locked{};
    try std.testing.expectEqual(
        field_lock.CompareVerdict.locked_compare,
        gate.compare(0x0B, test_regs.compare.enable | 0x09),
    );
    try std.testing.expectEqual(
        field_lock.CompareVerdict.locked_compare,
        gate.compare(test_regs.compare.enable | 0x09, test_regs.compare.enable | 0x07),
    );
    try std.testing.expectEqual(
        field_lock.CompareVerdict.locked_compare,
        gate.compare(test_regs.compare.enable | 0x09, 0x07),
    );
    try std.testing.expectEqual(@as(u32, 3), gate.levels);
    try std.testing.expect(!gate.quiet());
}

test "PVDLVL accepts two-step threshold programming without touching PVDE simultaneously" {
    var gate = field_lock.Locked{};
    try std.testing.expectEqual(field_lock.CompareVerdict.accepted, gate.compare(0x0B, 0x09));
    try std.testing.expectEqual(
        field_lock.CompareVerdict.accepted,
        gate.compare(0x09, test_regs.compare.enable | 0x09),
    );
    try std.testing.expectEqual(
        field_lock.CompareVerdict.accepted,
        gate.compare(test_regs.compare.enable | 0x09, 0x09),
    );
    try std.testing.expectEqual(@as(u32, 0), gate.levels);
}
