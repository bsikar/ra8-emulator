//! How the FP instruction groups name and reach the S/D bank. A register
//! field is a 4-bit V plus one extra bit X: single precision numbers it
//! V:X (S0-S31), double precision X:V, which on M-profile only reaches
//! D0-D15, so a double with X set names a register that does not exist.
//! Half precision uses the single numbering: it reads S[i]<15:0> and
//! writes Zeros(16):value.
const std = @import("std");

const fpu = @import("../../fpu/all.zig");

const chip_root = @import("../../../../root.zig");

const Format = fpu.format.Format;
const Bank = fpu.bank.Bank;

/// The register a V:X field pair names.
pub fn index(v: u4, x: u1, double: bool) u5 {
    const wide_v: u5 = v;
    const wide_x: u5 = x;
    return if (double) wide_x << 4 | wide_v else wide_v << 1 | wide_x;
}

/// False for a double register M-profile does not have (D16+).
pub fn exists(i: u5, double: bool) bool {
    return !double or i < 16;
}

pub fn read(comptime fmt: Format, bank: *const Bank, i: u5) fmt.Bits() {
    if (comptime fmt.width() == 64) return bank.readD(@intCast(i & 0xF));
    if (comptime fmt.width() == 16) return @truncate(bank.readS(i));
    return bank.readS(i);
}

pub fn write(comptime fmt: Format, bank: *Bank, i: u5, value: fmt.Bits()) void {
    if (comptime fmt.width() == 64) return bank.writeD(@intCast(i & 0xF), value);
    bank.writeS(i, value);
}

const fp_regs = @This();

const test_Bank = chip_root.core.cpu.fpu.bank.Bank;

const test_format = chip_root.core.cpu.fpu.format;

test "single registers are V:X and doubles X:V" {
    try std.testing.expectEqual(@as(u5, 31), fp_regs.index(15, 1, false));
    try std.testing.expectEqual(@as(u5, 6), fp_regs.index(3, 0, false));
    try std.testing.expectEqual(@as(u5, 19), fp_regs.index(3, 1, true));
    try std.testing.expectEqual(@as(u5, 3), fp_regs.index(3, 0, true));
}

test "M-profile has no D16 and above" {
    try std.testing.expect(fp_regs.exists(15, true));
    try std.testing.expect(!fp_regs.exists(16, true));
    try std.testing.expect(fp_regs.exists(31, false));
}

test "read and write go through the bank by precision" {
    var bank: test_Bank = .{};
    fp_regs.write(test_format.double, &bank, 1, 0x1122_3344_5566_7788);
    try std.testing.expectEqual(@as(u32, 0x5566_7788), fp_regs.read(test_format.single, &bank, 2));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), fp_regs.read(test_format.single, &bank, 3));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), fp_regs.read(test_format.double, &bank, 1));
}

test "half precision reads the low half and writes Zeros(16):value" {
    var bank: test_Bank = .{};
    bank.writeS(7, 0xABCD_1234);
    try std.testing.expectEqual(@as(u16, 0x1234), fp_regs.read(test_format.half, &bank, 7));
    fp_regs.write(test_format.half, &bank, 7, 0x5678);
    try std.testing.expectEqual(@as(u32, 0x5678), bank.readS(7));
}
