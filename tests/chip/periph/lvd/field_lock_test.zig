//! Covers src/chip/periph/lvd/field_lock.zig.
const std = @import("std");
const ra8 = @import("ra8");

const field_lock = ra8.chip.periph.lvd.field_lock;
const regs = ra8.chip.periph.lvd.regs;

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
    const landed = gate.filter(regs.control.dfdis, regs.control.dfdis | div_two);
    try std.testing.expectEqual(regs.control.dfdis | div_two, landed);
    try std.testing.expectEqual(@as(u32, 0), gate.filters);
}

test "FSAMP is held while the filter runs, and the other bits still land" {
    var gate = field_lock.Locked{};
    const landed = gate.filter(div_one, div_two | regs.control.rie);
    try std.testing.expectEqual(div_one | regs.control.rie, landed);
    try std.testing.expectEqual(@as(u32, 1), gate.filters);
    try std.testing.expect(!gate.quiet());
}

test "a read-modify-write that carries FSAMP along is not a violation" {
    var gate = field_lock.Locked{};
    const landed = gate.filter(div_one, div_one | regs.control.dfdis);
    try std.testing.expectEqual(div_one | regs.control.dfdis, landed);
    try std.testing.expectEqual(@as(u32, 0), gate.filters);
}

test "the gate reads the DFDIS standing before the store, not the one it carries" {
    var gate = field_lock.Locked{};
    const landed = gate.filter(div_one, div_two | regs.control.dfdis);
    try std.testing.expectEqual(div_one | regs.control.dfdis, landed);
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
        gate.compare(0x0B, regs.compare.enable | 0x09),
    );
    try std.testing.expectEqual(
        field_lock.CompareVerdict.locked_compare,
        gate.compare(regs.compare.enable | 0x09, regs.compare.enable | 0x07),
    );
    try std.testing.expectEqual(
        field_lock.CompareVerdict.locked_compare,
        gate.compare(regs.compare.enable | 0x09, 0x07),
    );
    try std.testing.expectEqual(@as(u32, 3), gate.levels);
    try std.testing.expect(!gate.quiet());
}

test "PVDLVL accepts two-step threshold programming without touching PVDE simultaneously" {
    var gate = field_lock.Locked{};
    try std.testing.expectEqual(field_lock.CompareVerdict.accepted, gate.compare(0x0B, 0x09));
    try std.testing.expectEqual(
        field_lock.CompareVerdict.accepted,
        gate.compare(0x09, regs.compare.enable | 0x09),
    );
    try std.testing.expectEqual(
        field_lock.CompareVerdict.accepted,
        gate.compare(regs.compare.enable | 0x09, 0x09),
    );
    try std.testing.expectEqual(@as(u32, 0), gate.levels);
}
