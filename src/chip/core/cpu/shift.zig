//! Shift_C from the Arm ARM: a value shifted by an amount, and the carry the
//! last bit shifted out leaves. An amount of zero returns the value and the
//! carry unchanged. Immediate shifts decode their amount with `immAmount`
//! first, because LSR and ASR #0 encode a shift of 32.
const std = @import("std");

pub const Kind = enum(u2) { lsl = 0, lsr = 1, asr = 2, ror = 3 };

pub const Shifted = struct {
    result: u32,
    carry: bool,
};

/// DecodeImmShift for the LSL/LSR/ASR forms: imm5 of zero means 32 for LSR
/// and ASR, and stays zero for LSL.
pub fn immAmount(kind: Kind, imm5: u5) u6 {
    if (imm5 == 0 and (kind == .lsr or kind == .asr)) return 32;
    return imm5;
}

pub fn shiftC(value: u32, kind: Kind, amount: u32, carry_in: bool) Shifted {
    if (amount == 0) return .{ .result = value, .carry = carry_in };
    return switch (kind) {
        .lsl => lsl(value, amount),
        .lsr => lsr(value, amount),
        .asr => asr(value, amount),
        .ror => ror(value, amount),
    };
}

fn bit(value: u32, n: u32) bool {
    return (value >> @intCast(n)) & 1 != 0;
}

fn lsl(value: u32, amount: u32) Shifted {
    if (amount > 32) return .{ .result = 0, .carry = false };
    if (amount == 32) return .{ .result = 0, .carry = bit(value, 0) };
    return .{ .result = value << @intCast(amount), .carry = bit(value, 32 - amount) };
}

fn lsr(value: u32, amount: u32) Shifted {
    if (amount > 32) return .{ .result = 0, .carry = false };
    if (amount == 32) return .{ .result = 0, .carry = bit(value, 31) };
    return .{ .result = value >> @intCast(amount), .carry = bit(value, amount - 1) };
}

fn asr(value: u32, amount: u32) Shifted {
    const signed: i32 = @bitCast(value);
    if (amount >= 32) return .{ .result = @bitCast(signed >> 31), .carry = bit(value, 31) };
    return .{ .result = @bitCast(signed >> @intCast(amount)), .carry = bit(value, amount - 1) };
}

fn ror(value: u32, amount: u32) Shifted {
    const n: u5 = @intCast(amount % 32);
    const result = if (n == 0) value else (value >> n) | (value << @intCast(32 - @as(u6, n)));
    return .{ .result = result, .carry = bit(result, 31) };
}

/// RRX: a rotate right by one through the carry flag, what ROR #0 encodes.
pub fn rrx(value: u32, carry_in: bool) Shifted {
    const top: u32 = if (carry_in) 1 << 31 else 0;
    return .{ .result = top | (value >> 1), .carry = value & 1 != 0 };
}

/// DecodeImmShift then Shift_C for a shift field of the 32-bit register
/// forms: type and imm5, where ROR #0 means RRX.
pub fn immShiftC(value: u32, kind: Kind, imm5: u5, carry_in: bool) Shifted {
    if (kind == .ror and imm5 == 0) return rrx(value, carry_in);
    return shiftC(value, kind, immAmount(kind, imm5), carry_in);
}

const shift = @This();

const Case = struct { value: u32, kind: shift.Kind, amount: u32, result: u32, carry: bool };

test "Shift_C matches the pseudocode, carry in clear" {
    const cases = [_]Case{
        .{ .value = 0x8000_0001, .kind = .lsl, .amount = 1, .result = 0x0000_0002, .carry = true },
        .{ .value = 0x0000_0001, .kind = .lsl, .amount = 31, .result = 0x8000_0000, .carry = false },
        .{ .value = 0x0000_0001, .kind = .lsl, .amount = 32, .result = 0, .carry = true },
        .{ .value = 0xFFFF_FFFF, .kind = .lsl, .amount = 33, .result = 0, .carry = false },
        .{ .value = 0x8000_0003, .kind = .lsr, .amount = 1, .result = 0x4000_0001, .carry = true },
        .{ .value = 0x8000_0000, .kind = .lsr, .amount = 32, .result = 0, .carry = true },
        .{ .value = 0x8000_0000, .kind = .asr, .amount = 4, .result = 0xF800_0000, .carry = false },
        .{ .value = 0x8000_0000, .kind = .asr, .amount = 32, .result = 0xFFFF_FFFF, .carry = true },
        .{ .value = 0x7FFF_FFFF, .kind = .asr, .amount = 40, .result = 0, .carry = false },
        .{ .value = 0x0000_0001, .kind = .ror, .amount = 1, .result = 0x8000_0000, .carry = true },
        .{ .value = 0x1234_5678, .kind = .ror, .amount = 32, .result = 0x1234_5678, .carry = false },
    };
    for (cases) |case| {
        const out = shift.shiftC(case.value, case.kind, case.amount, false);
        try std.testing.expectEqual(case.result, out.result);
        try std.testing.expectEqual(case.carry, out.carry);
    }
}

test "a zero amount keeps the value and the carry in" {
    const out = shift.shiftC(0x55, .lsr, 0, true);
    try std.testing.expectEqual(@as(u32, 0x55), out.result);
    try std.testing.expect(out.carry);
}

test "an immediate of zero means 32 for LSR and ASR only" {
    try std.testing.expectEqual(@as(u6, 32), shift.immAmount(.lsr, 0));
    try std.testing.expectEqual(@as(u6, 32), shift.immAmount(.asr, 0));
    try std.testing.expectEqual(@as(u6, 0), shift.immAmount(.lsl, 0));
    try std.testing.expectEqual(@as(u6, 7), shift.immAmount(.lsr, 7));
}

test "rrx rotates the carry into bit 31 and bit 0 out" {
    const out = shift.rrx(0x0000_0003, true);
    try std.testing.expectEqual(@as(u32, 0x8000_0001), out.result);
    try std.testing.expect(out.carry);
}

test "immShiftC reads ROR #0 as RRX and LSR #0 as a shift of 32" {
    try std.testing.expectEqual(@as(u32, 0x0000_0001), shift.immShiftC(0x0000_0002, .ror, 0, false).result);
    const lsr32 = shift.immShiftC(0x8000_0000, .lsr, 0, false);
    try std.testing.expectEqual(@as(u32, 0), lsr32.result);
    try std.testing.expect(lsr32.carry);
}
