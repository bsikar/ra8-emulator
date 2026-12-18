//! VPR and the predication it applies (RA8EMU-25). P0 (VPR bits 15:0)
//! has one bit per byte of a Q register; MASK01 (19:16) and MASK23
//! (23:20) count down the VPT block for beats 0-1 and 2-3. A predicated
//! write keeps the old byte wherever the effective mask bit is clear, and
//! an element counts as active by the bit of its lowest byte, as the
//! Arm ARM (DDI0553) pseudocode reads it.
const std = @import("std");

const qreg = @import("qreg.zig");

const Size = qreg.Size;

pub const Vpr = packed struct(u32) {
    p0: u16 = 0,
    mask01: u4 = 0,
    mask23: u4 = 0,
    reserved: u8 = 0,
};

/// Each mask bit widened to a whole byte of the vector.
pub fn expand(mask: u16) u128 {
    var out: u128 = 0;
    for (0..16) |i| {
        if (mask >> @intCast(i) & 1 == 1) out |= @as(u128, 0xFF) << @intCast(8 * i);
    }
    return out;
}

/// `new` where the mask is set, `old` everywhere else.
pub fn merge(old: u128, new: u128, mask: u16) u128 {
    const m = expand(mask);
    return (new & m) | (old & ~m);
}

/// Whether element `e` of that size is active under the mask.
pub fn active(mask: u16, size: Size, e: u8) bool {
    const byte: u4 = @intCast(@as(u16, e) * (qreg.bits(size) / 8));
    return mask >> byte & 1 == 1;
}

/// The four mask bits beat `beat` (bytes 4*beat to 4*beat+3) runs under.
pub fn beatMask(mask: u16, beat: u2) u4 {
    return @truncate(mask >> (@as(u4, beat) * 4));
}

const predicate = @This();

test "VPR fields sit where the Arm ARM puts them" {
    const vpr: predicate.Vpr = @bitCast(@as(u32, 0x0042_F00F));
    try std.testing.expectEqual(@as(u16, 0xF00F), vpr.p0);
    try std.testing.expectEqual(@as(u4, 0x2), vpr.mask01);
    try std.testing.expectEqual(@as(u4, 0x4), vpr.mask23);
}

test "expand widens each bit to a byte" {
    try std.testing.expectEqual(@as(u128, 0xFF00_00FF), predicate.expand(0b1001));
    try std.testing.expectEqual(~@as(u128, 0), predicate.expand(0xFFFF));
}

test "merge keeps the old bytes where the mask is clear" {
    const old: u128 = 0x1111_1111_1111_1111_1111_1111_1111_1111;
    const new: u128 = 0x2222_2222_2222_2222_2222_2222_2222_2222;
    const out = predicate.merge(old, new, 0x00F0);
    try std.testing.expectEqual(@as(u128, 0x1111_1111_1111_1111_2222_2222_1111_1111), out);
}

test "an element is active by its lowest byte's bit" {
    try std.testing.expect(predicate.active(0x0010, .word, 1));
    try std.testing.expect(!predicate.active(0x0020, .word, 1));
    try std.testing.expect(predicate.active(0x4000, .half, 7));
    try std.testing.expect(predicate.active(0x8000, .byte, 15));
}

test "beat masks are four bytes each" {
    try std.testing.expectEqual(@as(u4, 0xA), predicate.beatMask(0xA5C3, 3));
    try std.testing.expectEqual(@as(u4, 0x3), predicate.beatMask(0xA5C3, 0));
}
