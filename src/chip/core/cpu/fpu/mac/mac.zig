//! The chained multiply-accumulates from the Arm ARM (DDI0553): VMLA, VMLS,
//! VNMLA and VNMLS. Each is FPMul then FPAdd, two roundings, with FPNeg
//! applied to the product or the accumulator as the encoding asks. Flags
//! from both steps land in the same FPSCR, and FPNeg flips a NaN's sign like
//! any other value, so a NaN product or accumulator comes out negated.
const std = @import("std");

const add_mod = @import("../add/add.zig");
const Format = @import("../format.zig").Format;
const Fpscr = @import("../fpscr.zig").Fpscr;
const mul_mod = @import("../mul/mul.zig");

const chip_root = @import("../../../../root.zig");

pub const vectors = @import("vectors.zig");

/// VMLA: d + n*m.
pub fn mla(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    const product = mul_mod.mul(fmt, n, m, fpscr);
    return add_mod.add(fmt, d, product, fpscr);
}

/// VMLS: d + FPNeg(n*m).
pub fn mls(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    const product = mul_mod.mul(fmt, n, m, fpscr);
    return add_mod.add(fmt, d, neg(fmt, product), fpscr);
}

/// VNMLA: FPNeg(d) + FPNeg(n*m).
pub fn nmla(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    const product = mul_mod.mul(fmt, n, m, fpscr);
    return add_mod.add(fmt, neg(fmt, d), neg(fmt, product), fpscr);
}

/// VNMLS: FPNeg(d) + n*m.
pub fn nmls(comptime fmt: Format, d: fmt.Bits(), n: fmt.Bits(), m: fmt.Bits(), fpscr: *Fpscr) fmt.Bits() {
    const product = mul_mod.mul(fmt, n, m, fpscr);
    return add_mod.add(fmt, neg(fmt, d), product, fpscr);
}

fn neg(comptime fmt: Format, op: fmt.Bits()) fmt.Bits() {
    return op ^ mul_mod.signBit(fmt);
}

const format = chip_root.core.cpu.fpu.format;

const mac = @This();

const test_Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

test "the four forms agree on 1, 2 and 3 in single precision" {
    var fpscr = test_Fpscr{};
    const d: u32 = 0x3F80_0000;
    const n: u32 = 0x4000_0000;
    const m: u32 = 0x4040_0000;
    try std.testing.expectEqual(@as(u32, 0x40E0_0000), mac.mla(format.single, d, n, m, &fpscr));
    try std.testing.expectEqual(@as(u32, 0xC0A0_0000), mac.mls(format.single, d, n, m, &fpscr));
    try std.testing.expectEqual(@as(u32, 0xC0E0_0000), mac.nmla(format.single, d, n, m, &fpscr));
    try std.testing.expectEqual(@as(u32, 0x40A0_0000), mac.nmls(format.single, d, n, m, &fpscr));
    try std.testing.expectEqual(test_Fpscr{}, fpscr);
}

test "flags from the multiply survive the add" {
    var fpscr = test_Fpscr{};
    _ = mac.mla(format.single, 0x0000_0000, 0x3F80_0001, 0x3F80_0001, &fpscr);
    try std.testing.expectEqual(@as(u1, 1), fpscr.ixc);
}

test {
    _ = vectors;
}
