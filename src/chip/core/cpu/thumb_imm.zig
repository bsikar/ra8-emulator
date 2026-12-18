//! ThumbExpandImm_C: the 12-bit "modified immediate" of the 32-bit data
//! processing encodings, i:imm3:imm8, turned into a 32-bit value and the
//! carry it leaves.
//!
//! A top two bits of zero repeat imm8 in one of four byte patterns and leave
//! the carry alone; a repeat of a zero byte is UNPREDICTABLE and comes back
//! null. Otherwise 1:imm12[6:0] is rotated right by imm12[11:7], and the
//! carry is bit 31 of the result.
const std = @import("std");

const Instr = @import("instr.zig").Instr;
const shift = @import("shift.zig");

const chip_root = @import("../../root.zig");

pub fn imm12(instr: Instr) u12 {
    const i: u12 = @intCast((instr.hw1 >> 10) & 0x1);
    const imm3: u12 = @intCast((instr.hw2 >> 12) & 0x7);
    const imm8: u12 = @intCast(instr.hw2 & 0xFF);
    return (i << 11) | (imm3 << 8) | imm8;
}

pub fn expandC(imm: u12, carry_in: bool) ?shift.Shifted {
    const imm8: u32 = imm & 0xFF;
    if (imm >> 10 == 0) {
        const pattern: u2 = @intCast(imm >> 8);
        if (pattern != 0 and imm8 == 0) return null;
        const value: u32 = switch (pattern) {
            0 => imm8,
            1 => (imm8 << 16) | imm8,
            2 => (imm8 << 24) | (imm8 << 8),
            3 => imm8 *% 0x0101_0101,
        };
        return .{ .result = value, .carry = carry_in };
    }
    const unrotated: u32 = 0x80 | (imm & 0x7F);
    const rotated = std.math.rotr(u32, unrotated, @as(u5, @intCast(imm >> 7)));
    return .{ .result = rotated, .carry = rotated >> 31 != 0 };
}

/// Whether the encoding's immediate is one ThumbExpandImm accepts.
pub fn valid(instr: Instr) bool {
    return expandC(imm12(instr), false) != null;
}

const thumb_imm = @This();

const test_Instr = chip_root.core.cpu.instr.Instr;

fn expect(imm: u12, carry_in: bool, value: u32, carry: bool) !void {
    const got = thumb_imm.expandC(imm, carry_in) orelse return error.Unpredictable;
    try std.testing.expectEqual(value, got.result);
    try std.testing.expectEqual(carry, got.carry);
}

test "imm12 assembles i:imm3:imm8" {
    const instr: test_Instr = .{ .address = 0, .hw1 = 0xF44F, .hw2 = 0x4225, .size = 4 };
    try std.testing.expectEqual(@as(u12, 0xC25), thumb_imm.imm12(instr));
}

test "the four byte patterns keep the carry" {
    try expect(0x0AB, true, 0x0000_00AB, true);
    try expect(0x1AB, false, 0x00AB_00AB, false);
    try expect(0x2AB, true, 0xAB00_AB00, true);
    try expect(0x3AB, false, 0xABAB_ABAB, false);
}

test "a repeated zero byte is unpredictable" {
    try std.testing.expect(thumb_imm.expandC(0x100, false) == null);
    try std.testing.expect(thumb_imm.expandC(0x200, false) == null);
    try std.testing.expect(thumb_imm.expandC(0x300, false) == null);
    try expect(0x000, false, 0, false);
}

test "a rotated constant takes the carry from bit 31" {
    try expect(0xC25, true, 0x0000_A500, false);
    try expect(0x400, false, 0x8000_0000, true);
    try expect(0xF80, true, 0x0000_0100, false);
    try expect(0x4FF, false, 0x7F80_0000, false);
}
