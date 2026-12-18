//! MVE's Q0-Q7 (RA8EMU-25), aliased onto the FP bank as the Arm ARM
//! (DDI0553) defines it: Q[n] is D[2n+1]:D[2n], so S[4n] holds bytes 0-3.
//! Elements are numbered from the low end, the way Elem[] numbers them,
//! and an element index must be below `lanes(size)`.
const std = @import("std");

const Bank = @import("../fpu/bank.zig").Bank;

const chip_root = @import("../../../root.zig");

pub const Size = enum(u2) { byte = 0, half = 1, word = 2 };

/// The element width in bits: 8, 16 or 32.
pub fn bits(size: Size) u8 {
    return @as(u8, 8) << @backingInt(size);
}

/// How many elements of that size a 128-bit vector holds: 16, 8 or 4.
pub fn lanes(size: Size) u8 {
    return @as(u8, 16) >> @backingInt(size);
}

pub fn read(bank: *const Bank, q: u3) u128 {
    const base: u5 = @as(u5, q) * 4;
    var value: u128 = 0;
    for (0..4) |k| {
        value |= @as(u128, bank.s[base + k]) << @intCast(32 * k);
    }
    return value;
}

pub fn write(bank: *Bank, q: u3, value: u128) void {
    const base: u5 = @as(u5, q) * 4;
    for (0..4) |k| {
        bank.s[base + k] = @truncate(value >> @intCast(32 * k));
    }
}

fn mask(size: Size) u128 {
    return (@as(u128, 1) << @intCast(bits(size))) - 1;
}

fn shift(size: Size, e: u8) u7 {
    return @intCast(@as(u16, e) * bits(size));
}

/// Element `e`, zero-extended to 32 bits.
pub fn elem(value: u128, size: Size, e: u8) u32 {
    return @truncate(value >> shift(size, e) & mask(size));
}

/// `value` with element `e` replaced by the low bits of `x`.
pub fn setElem(value: u128, size: Size, e: u8, x: u32) u128 {
    const s = shift(size, e);
    const cleared = value & ~(mask(size) << s);
    return cleared | ((@as(u128, x) & mask(size)) << s);
}

const qreg = @This();

const test_Bank = chip_root.core.cpu.fpu.bank.Bank;

test "Q1 is D3:D2, S4 holding the low word" {
    var bank: test_Bank = .{};
    bank.writeS(4, 0x0302_0100);
    bank.writeS(5, 0x0706_0504);
    bank.writeD(3, 0x0F0E_0D0C_0B0A_0908);
    try std.testing.expectEqual(@as(u128, 0x0F0E0D0C_0B0A0908_07060504_03020100), qreg.read(&bank, 1));
}

test "write Q7 then read it back through S28-S31" {
    var bank: test_Bank = .{};
    qreg.write(&bank, 7, 0xDDDDDDDD_CCCCCCCC_BBBBBBBB_AAAAAAAA);
    try std.testing.expectEqual(@as(u32, 0xAAAA_AAAA), bank.readS(28));
    try std.testing.expectEqual(@as(u32, 0xDDDD_DDDD), bank.readS(31));
    try std.testing.expectEqual(@as(u32, 0), bank.readS(27));
}

test "element widths and counts" {
    try std.testing.expectEqual(@as(u8, 16), qreg.lanes(.byte));
    try std.testing.expectEqual(@as(u8, 8), qreg.lanes(.half));
    try std.testing.expectEqual(@as(u8, 4), qreg.lanes(.word));
    try std.testing.expectEqual(@as(u8, 32), qreg.bits(.word));
}

test "elem and setElem number from the low end" {
    const v: u128 = 0x0F0E0D0C_0B0A0908_07060504_03020100;
    try std.testing.expectEqual(@as(u32, 0x0F), qreg.elem(v, .byte, 15));
    try std.testing.expectEqual(@as(u32, 0x0504), qreg.elem(v, .half, 2));
    try std.testing.expectEqual(@as(u32, 0x0F0E_0D0C), qreg.elem(v, .word, 3));
    const w = qreg.setElem(v, .half, 7, 0xABCD_1234);
    try std.testing.expectEqual(@as(u128, 0x12340D0C_0B0A0908_07060504_03020100), w);
    try std.testing.expectEqual(@as(u128, 0xFF), qreg.setElem(0, .byte, 0, 0xFFFF));
}
