//! RV32M integer multiply and divide execution helper (RA8EMU-1466).
//!
//! Implements all 8 M-extension instructions with exact RISC-V corner-case
//! semantics for division by zero and signed `INT32_MIN / -1` overflow.
const std = @import("std");

pub fn exec(funct3: u3, lhs: u32, rhs: u32) u32 {
    return switch (funct3) {
        0b000 => lhs *% rhs, // MUL
        0b001 => mulh(lhs, rhs), // MULH (signed x signed)
        0b010 => mulhsu(lhs, rhs), // MULHSU (signed x unsigned)
        0b011 => mulhu(lhs, rhs), // MULHU (unsigned x unsigned)
        0b100 => divSigned(lhs, rhs), // DIV
        0b101 => if (rhs == 0) 0xFFFF_FFFF else lhs / rhs, // DIVU
        0b110 => remSigned(lhs, rhs), // REM
        0b111 => if (rhs == 0) lhs else lhs % rhs, // REMU
    };
}

fn mulh(lhs: u32, rhs: u32) u32 {
    const a: i64 = @as(i32, @bitCast(lhs));
    const b: i64 = @as(i32, @bitCast(rhs));
    const prod: u64 = @bitCast(a * b);
    return @truncate(prod >> 32);
}

fn mulhsu(lhs: u32, rhs: u32) u32 {
    const a: i64 = @as(i32, @bitCast(lhs));
    const b: i64 = @intCast(rhs);
    const prod: u64 = @bitCast(a * b);
    return @truncate(prod >> 32);
}

fn mulhu(lhs: u32, rhs: u32) u32 {
    const prod: u64 = @as(u64, lhs) * @as(u64, rhs);
    return @truncate(prod >> 32);
}

fn divSigned(lhs: u32, rhs: u32) u32 {
    if (rhs == 0) return 0xFFFF_FFFF;
    const a: i32 = @bitCast(lhs);
    const b: i32 = @bitCast(rhs);
    if (a == std.math.minInt(i32) and b == -1) return @bitCast(a);
    return @bitCast(@divTrunc(a, b));
}

fn remSigned(lhs: u32, rhs: u32) u32 {
    if (rhs == 0) return lhs;
    const a: i32 = @bitCast(lhs);
    const b: i32 = @bitCast(rhs);
    if (a == std.math.minInt(i32) and b == -1) return 0;
    return @bitCast(@rem(a, b));
}

// --- tests ---

test "RV32M multiply variants match exact 64-bit signed/unsigned high halves" {
    try std.testing.expectEqual(@as(u32, 42), exec(0b000, 6, 7));
    // (-2) * (-3) = +6 -> high word 0
    try std.testing.expectEqual(@as(u32, 0), exec(0b001, @bitCast(@as(i32, -2)), @bitCast(@as(i32, -3))));
    // (-1) * 0xFFFF_FFFF (unsigned) = -0xFFFF_FFFF -> high word 0xFFFF_FFFF
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), exec(0b010, 0xFFFF_FFFF, 0xFFFF_FFFF));
    // 0x8000_0000 * 0x8000_0000 = 0x4000_0000_0000_0000 -> high word 0x4000_0000
    try std.testing.expectEqual(@as(u32, 0x4000_0000), exec(0b011, 0x8000_0000, 0x8000_0000));
}

test "RV32M divide and remainder honor zero and INT32_MIN/-1 corner cases" {
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), exec(0b100, 123, 0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), exec(0b101, 123, 0));
    try std.testing.expectEqual(@as(u32, 123), exec(0b110, 123, 0));
    try std.testing.expectEqual(@as(u32, 123), exec(0b111, 123, 0));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), exec(0b100, 0x8000_0000, 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u32, 0), exec(0b110, 0x8000_0000, 0xFFFF_FFFF));
    // -7 / 2 = -3 rem -1
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -3))), exec(0b100, @bitCast(@as(i32, -7)), 2));
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -1))), exec(0b110, @bitCast(@as(i32, -7)), 2));
}
