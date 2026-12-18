//! ConditionPassed from the Arm ARM: whether a 4-bit condition holds against
//! APSR.NZCV. B<cond> uses it directly; IT will use it for each instruction
//! in the block.
const std = @import("std");

const flags = @import("flags.zig");

const chip_root = @import("../../root.zig");

pub fn passed(cond: u4, xpsr: u32) bool {
    const n = xpsr & flags.bits.n != 0;
    const z = xpsr & flags.bits.z != 0;
    const c = xpsr & flags.bits.c != 0;
    const v = xpsr & flags.bits.v != 0;
    const base = switch (cond >> 1) {
        0 => z, // EQ / NE
        1 => c, // CS / CC
        2 => n, // MI / PL
        3 => v, // VS / VC
        4 => c and !z, // HI / LS
        5 => n == v, // GE / LT
        6 => n == v and !z, // GT / LE
        else => true, // AL
    };
    // An odd condition inverts the even one, except 0b1111, which is AL too.
    if (cond & 1 != 0 and cond != 0xF) return !base;
    return base;
}

const test_cond = @This();

const test_flags = chip_root.core.cpu.flags;

const N = test_flags.bits.n;

const Z = test_flags.bits.z;

const C = test_flags.bits.c;

const V = test_flags.bits.v;

/// The reference: ConditionPassed spelled out per condition.
fn reference(c: u4, apsr: u32) bool {
    const n = apsr & N != 0;
    const z = apsr & Z != 0;
    const cf = apsr & C != 0;
    const v = apsr & V != 0;
    return switch (c) {
        0x0 => z,
        0x1 => !z,
        0x2 => cf,
        0x3 => !cf,
        0x4 => n,
        0x5 => !n,
        0x6 => v,
        0x7 => !v,
        0x8 => cf and !z,
        0x9 => !cf or z,
        0xA => n == v,
        0xB => n != v,
        0xC => !z and n == v,
        0xD => z or n != v,
        0xE, 0xF => true,
    };
}

test "every condition against every NZCV combination" {
    for (0..16) |nzcv| {
        const apsr: u32 = @as(u32, @intCast(nzcv)) << 28;
        for (0..16) |c| {
            const code: u4 = @intCast(c);
            try std.testing.expectEqual(reference(code, apsr), test_cond.passed(code, apsr | 0x0100_0000));
        }
    }
}
