//! VFPExpandImm from the Arm ARM (DDI0553): the eight-bit immediate of
//! VMOV (immediate) widened to a single or double. imm8 = a:b:cd:efgh
//! gives sign a, an exponent of NOT(b), then b repeated, then cd, and a
//! fraction that starts with efgh. Every value is (-1)^a * (16 + efgh) / 16
//! * 2^(NOT(b):cd - 3), so 0x70 is 1.0 and 0x00 is 2.0.

const std = @import("std");

const Format = @import("format.zig").Format;

const chip_root = @import("../../../root.zig");

pub fn expandImm(comptime fmt: Format, imm8: u8) fmt.Bits() {
    const e: u6 = fmt.exp_bits;
    const f: u7 = fmt.frac_bits;
    const b: u64 = imm8 >> 6 & 1;
    const repeated: u64 = if (b == 1) (@as(u64, 1) << (e - 3)) - 1 else 0;
    const exp: u64 = (b ^ 1) << (e - 1) | repeated << 2 | (imm8 >> 4 & 3);
    const frac: u64 = @as(u64, imm8 & 0xF) << @intCast(f - 4);
    return fmt.pack(@intCast(imm8 >> 7), @intCast(exp), @intCast(frac));
}

const fpu = chip_root.core.cpu.fpu;

/// The value the Arm ARM gives for imm8 = a:b:cd:efgh, computed in float
/// arithmetic as an independent check on the bit assembly.
fn value(imm8: u8) f64 {
    const sign: f64 = if (imm8 >> 7 == 1) -1 else 1;
    const b: i32 = imm8 >> 6 & 1;
    const cd: i32 = imm8 >> 4 & 3;
    const scale: i32 = ((b ^ 1) << 2 | cd) - 3;
    const frac: f64 = @floatFromInt(16 + @as(u32, imm8 & 0xF));
    return sign * frac / 16 * std.math.pow(f64, 2, @floatFromInt(scale));
}

test "all 256 single immediates match the formula" {
    var imm8: u32 = 0;
    while (imm8 < 256) : (imm8 += 1) {
        const want: f32 = @floatCast(value(@intCast(imm8)));
        try std.testing.expectEqual(@as(u32, @bitCast(want)), fpu.imm.expandImm(fpu.format.single, @intCast(imm8)));
    }
}

test "all 256 double immediates match the formula" {
    var imm8: u32 = 0;
    while (imm8 < 256) : (imm8 += 1) {
        const want = value(@intCast(imm8));
        try std.testing.expectEqual(@as(u64, @bitCast(want)), fpu.imm.expandImm(fpu.format.double, @intCast(imm8)));
    }
}
