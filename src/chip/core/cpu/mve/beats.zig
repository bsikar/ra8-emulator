//! Beat-wise execution of an MVE instruction (RA8EMU-107): the byte
//! lanes it writes are the VPT element mask cut down to the beats EPSR.ECI
//! says are still to run, and when it retires VPT advances over the beats
//! that ran and ECI moves on (B0 done becomes A0). In an IT block the IT
//! byte is IT state and every beat runs.
const std = @import("std");

const eci = @import("eci.zig");
const Vpr = @import("predicate.zig").Vpr;
const vpt = @import("vpt.zig");

const chip_root = @import("../../../root.zig");

/// The byte lanes of the beats still to run.
pub fn pending(it: u8) u16 {
    return eci.beatMask(eci.fromIt(it));
}

/// The byte lanes a predicated instruction writes.
pub fn mask(vpr: Vpr, it: u8) u16 {
    return vpt.elementMask(vpr) & pending(it);
}

/// VPR and the IT byte once the instruction retires.
pub const Retired = struct { vpr: Vpr, it: u8 };

pub fn retire(vpr: Vpr, it: u8) Retired {
    return .{ .vpr = vpt.advanceBeats(vpr, pending(it)), .it = eci.next(it) };
}

const beats = @This();

const test_vpt = chip_root.core.cpu.mve.vpt;

const test_Vpr = chip_root.core.cpu.mve.predicate.Vpr;

test "ECI cuts the VPT mask down to the beats still to run" {
    const vpr: test_Vpr = .{ .p0 = 0x0F0F, .mask01 = 0b1000, .mask23 = 0b1000 };
    try std.testing.expectEqual(@as(u16, 0x0F0F), beats.mask(vpr, 0x00));
    try std.testing.expectEqual(@as(u16, 0x0F00), beats.mask(vpr, 0x20));
    try std.testing.expectEqual(@as(u16, 0xFFF0), beats.mask(.{}, 0x10));
    try std.testing.expectEqual(@as(u16, 0xFFFF), beats.mask(.{}, 0x28));
}

test "retiring moves B0 done on to A0 and clears the rest" {
    try std.testing.expectEqual(@as(u8, 0x10), beats.retire(.{}, 0x50).it);
    try std.testing.expectEqual(@as(u8, 0x00), beats.retire(.{}, 0x40).it);
    try std.testing.expectEqual(@as(u8, 0x28), beats.retire(.{}, 0x28).it);
}

test "a resumed instruction only inverts and shifts for the beats it ran" {
    const vpr: test_Vpr = .{ .p0 = 0x0000, .mask01 = 0b1100, .mask23 = 0b1100 };
    const full = test_vpt.advanceBeats(vpr, 0xFFFF);
    try std.testing.expectEqual(test_vpt.advance(vpr), full);
    try std.testing.expectEqual(@as(u16, 0xFFFF), full.p0);
    const late = test_vpt.advanceBeats(vpr, 0xF000);
    try std.testing.expectEqual(@as(u16, 0xF000), late.p0);
    try std.testing.expectEqual(@as(u4, 0b1100), late.mask01);
    try std.testing.expectEqual(@as(u4, 0b1000), late.mask23);
    const half = test_vpt.advanceBeats(vpr, 0xFFF0);
    try std.testing.expectEqual(@as(u4, 0b1000), half.mask01);
    try std.testing.expectEqual(@as(u4, 0b1100), test_vpt.advanceBeats(vpr, 0xFF00).mask01);
}
