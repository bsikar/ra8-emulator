//! MENTRYR: the program/erase mode gate, the key that opens it, and the
//! pause bit that halts programming without leaving the mode.
//!
//! Split out of src/chip/periph/mram/mram.zig the way init.zig holds MSUINITR:
//! the block file keeps the sequencer's rules, this one keeps the one
//! register those rules turn on. What it decides is the whole register: an
//! access narrower than the register carries no key, a value whose high half
//! is not 0xAA carries the wrong one, and only a keyed access moves the
//! state. The caller still owns the shadow word and what leaving the mode
//! releases, because those belong to the controller rather than to MENTRYR.
//!
//! THE KEY IS WRITE-ONLY. status() answers the mode bit and the pause bit
//! and never the key, which is what lets the driver's own read-modify-write
//! of MENTRYR work: it reads back what it may legally write again.

const std = @import("std");

const lanes = @import("../lanes.zig");
const mram_regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

const regs = mram_regs.regs;
const field = mram_regs.field;

/// What a store to MENTRYR did.
pub const Outcome = enum {
    /// It carried no key, so nothing moved.
    refused,
    /// It left program/erase mode set, pause bit included.
    entered,
    /// It left program/erase mode.
    left,
};

pub const Entry = struct {
    in_pe_mode: bool = false,
    /// MENTRYR.PCKA: the keyed pause pattern halted programming.
    paused: bool = false,
    /// Stores whose high half was not the 0xAA key.
    keyless: u32 = 0,
    /// Stores naming less than the whole register.
    narrow_writes: u32 = 0,

    pub fn quiet(self: *const Entry) bool {
        return self.keyless == 0 and self.narrow_writes == 0;
    }

    /// MENTRYR as it reads back: the mode bit, plus the pause gate when one
    /// is standing. The key is never among them.
    pub fn status(self: *const Entry) u32 {
        if (!self.in_pe_mode) return 0;
        return field.mentry | (if (self.paused) field.pcka else 0);
    }

    /// Take a store. The key has to be carried by the access itself, never
    /// read out of what an earlier keyed store left behind.
    pub fn write(self: *Entry, byte: u32, width: u3, value: u32) Outcome {
        if (!namesRegister(byte, width)) {
            self.narrow_writes +%= 1;
            return .refused;
        }
        const carried = value & lanes.named(byte, width);
        if (carried & field.key_mask != field.key) {
            self.keyless +%= 1;
            return .refused;
        }
        self.in_pe_mode = carried & field.mentry != 0;
        if (self.in_pe_mode) {
            self.paused = carried & field.pcka != 0;
            return .entered;
        }
        self.paused = false;
        return .left;
    }
};

/// An access carries the key only when it starts at lane 0 and is at least
/// as wide as the register. Wider is still fine: a word store of a halfword
/// register carries it.
pub fn namesRegister(byte: u32, width: u3) bool {
    return byte == 0 and width >= regs.mentryr_bytes;
}

const entry_reg = @This();

const test_field = chip_root.periph.mram.field;

test "a keyed word store enters program/erase mode" {
    var unit: entry_reg.Entry = .{};
    try std.testing.expectEqual(entry_reg.Outcome.entered, unit.write(0, 2, 0xAA80));
    try std.testing.expect(unit.in_pe_mode);
    try std.testing.expectEqual(test_field.mentry, unit.status());
}

test "the key never reads back" {
    var unit: entry_reg.Entry = .{};
    _ = unit.write(0, 2, 0xAA80);
    try std.testing.expectEqual(@as(u32, 0), unit.status() & test_field.key_mask);
}

test "the keyed pause pattern raises PCKA and it reads back" {
    var unit: entry_reg.Entry = .{};
    _ = unit.write(0, 2, 0xAA80);
    try std.testing.expectEqual(entry_reg.Outcome.entered, unit.write(0, 2, 0xAAC0));
    try std.testing.expect(unit.paused);
    try std.testing.expectEqual(test_field.mentry | test_field.pcka, unit.status());
}

test "the keyed resume pattern drops PCKA and stays in the mode" {
    var unit: entry_reg.Entry = .{};
    _ = unit.write(0, 2, 0xAAC0);
    _ = unit.write(0, 2, 0xAA80);
    try std.testing.expect(unit.in_pe_mode);
    try std.testing.expect(!unit.paused);
    try std.testing.expectEqual(test_field.mentry, unit.status());
}

test "leaving program/erase mode drops a standing pause" {
    var unit: entry_reg.Entry = .{};
    _ = unit.write(0, 2, 0xAAC0);
    try std.testing.expectEqual(entry_reg.Outcome.left, unit.write(0, 2, 0xAA00));
    try std.testing.expect(!unit.paused);
    try std.testing.expectEqual(@as(u32, 0), unit.status());
}

test "a pause bit with no mode bit is not program/erase mode" {
    var unit: entry_reg.Entry = .{};
    try std.testing.expectEqual(entry_reg.Outcome.left, unit.write(0, 2, 0xAA40));
    try std.testing.expect(!unit.in_pe_mode);
    try std.testing.expectEqual(@as(u32, 0), unit.status());
}

test "a byte store carries no key and moves nothing" {
    var unit: entry_reg.Entry = .{};
    _ = unit.write(0, 2, 0xAA80);
    try std.testing.expectEqual(entry_reg.Outcome.refused, unit.write(0, 1, 0xC0));
    try std.testing.expect(!unit.paused);
    try std.testing.expectEqual(@as(u32, 1), unit.narrow_writes);
}

test "a keyless word store is counted and moves nothing" {
    var unit: entry_reg.Entry = .{};
    try std.testing.expectEqual(entry_reg.Outcome.refused, unit.write(0, 4, 0x0000_00C0));
    try std.testing.expect(!unit.in_pe_mode);
    try std.testing.expectEqual(@as(u32, 1), unit.keyless);
    try std.testing.expect(!unit.quiet());
}

test "a word store of the halfword register still carries the key" {
    var unit: entry_reg.Entry = .{};
    try std.testing.expectEqual(entry_reg.Outcome.entered, unit.write(0, 4, 0x0000_AAC0));
    try std.testing.expect(unit.paused);
}
