//! MVE VBRSR, bit reverse and shift right (RA8EMU-25), from its pseudocode
//! in the Arm ARM (DDI0553): every lane's bits are reversed and the low
//! Rm[7:0] bits of the reversal are kept, all of it when Rm[7:0] reaches
//! the element width and none of it when Rm[7:0] is zero.
const std = @import("std");

const qreg = @import("../../qreg.zig");
pub const vectors = @import("vectors.zig");

const Size = qreg.Size;

/// One element: `e` bit-reversed within `width` bits, keeping `keep` bits.
pub fn element(e: u32, width: u6, keep: u8) u32 {
    if (keep == 0) return 0;
    const reversed = @bitReverse(e) >> @intCast(32 - @as(u7, width));
    if (keep >= width) return reversed;
    return reversed >> @intCast(width - keep);
}

/// Every lane of `a` through `element`, with the bit count from `rm`.
pub fn reverseShift(a: u128, rm: u32, size: Size) u128 {
    const width: u6 = @intCast(qreg.bits(size));
    const keep: u8 = @truncate(rm);
    var out: u128 = 0;
    for (0..qreg.lanes(size)) |k| {
        const lane: u8 = @intCast(k);
        out = qreg.setElem(out, size, lane, element(qreg.elem(a, size, lane), width, keep));
    }
    return out;
}

const br = @This();

test "a full-width reversal of one element" {
    try std.testing.expectEqual(@as(u32, 0x80), br.element(0x01, 8, 8));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), br.element(0x1, 32, 32));
}

test "keeping fewer bits shifts the reversal right" {
    try std.testing.expectEqual(@as(u32, 0b011), br.element(0b0000_0110, 8, 3));
}

test "zero bits kept clears the lane, a count past the width keeps all" {
    try std.testing.expectEqual(@as(u32, 0), br.element(0xFFFF, 16, 0));
    try std.testing.expectEqual(@as(u32, 0x8000), br.element(0x1, 16, 255));
}

test "only Rm's bottom byte counts" {
    try std.testing.expectEqual(@as(u128, 0), br.reverseShift(0xFF, 0x100, .byte));
}

test {
    _ = vectors;
}
