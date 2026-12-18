//! Conformance vectors for VFMA, VFMS, VFNMA and VFNMS, worked from
//! FPMulAdd and FPNeg in the Arm ARM (DDI0553). Finite results were checked
//! against an exact rational model rounded per mode. They cover the single
//! rounding (where the chained forms would differ), three-way NaN priority,
//! the quiet-NaN addend with infinity times zero, signed zeros, overflow,
//! and terms far enough apart that one only decides the rounding.
const std = @import("std");

const defs = @import("types.zig");

const chip_root = @import("../../../../root.zig");

const case = defs.case;
const vector = defs.vector;
pub const V32 = defs.V32;
pub const V64 = defs.V64;

const fma32_01 = @import("fma32_01.zig");
const fma32_02 = @import("fma32_02.zig");

pub const fma32 = fma32_01.values ++
    fma32_02.values;

const others32_01 = @import("others32_01.zig");

const others32 = others32_01.values;

const all64_01 = @import("all64_01.zig");

pub const all64 = all64_01.values;

pub const claimed = [_][]const u8{
    "VFMA, VFMS (floating-point)",
    "VFNMA",
    "VFNMS",
};

pub const covered = vector.encodingsOf(case.Ternary(u32), case.Result(u32), &fma32) ++
    vector.encodingsOf(case.Ternary(u32), case.Result(u32), &others32) ++
    vector.encodingsOf(case.Ternary(u64), case.Result(u64), &all64);

const format = chip_root.core.cpu.fpu.format;

const fma = chip_root.core.cpu.fpu.fma;

const test_case = chip_root.core.cpu.fpu.case;

const vectors = @This();

fn run(
    comptime fmt: format.Format,
    op: test_case.FusedOp,
    d: fmt.Bits(),
    n: fmt.Bits(),
    m: fmt.Bits(),
    fpscr: *chip_root.core.cpu.fpu.fpscr.Fpscr,
) fmt.Bits() {
    return switch (op) {
        .vfma => fma.vfma(fmt, d, n, m, fpscr),
        .vfms => fma.vfms(fmt, d, n, m, fpscr),
        .vfnma => fma.vfnma(fmt, d, n, m, fpscr),
        .vfnms => fma.vfnms(fmt, d, n, m, fpscr),
    };
}

fn expectVectors(comptime fmt: format.Format, vs: anytype) !void {
    for (vs) |v| {
        var fpscr = v.input.fpscr();
        const bits = run(fmt, v.input.op, v.input.d, v.input.n, v.input.m, &fpscr);
        const got = test_case.Result(fmt.Bits()){ .bits = bits, .flags = test_case.flagsOf(fpscr) };
        if (!std.meta.eql(got, v.expect)) {
            std.debug.print(
                "{s} {s}: got {x} flags {x}, want {x} flags {x}\n",
                .{ v.encoding, v.name, got.bits, got.flags, v.expect.bits, v.expect.flags },
            );
            return error.TestExpectedEqual;
        }
    }
}

test "VFMA.F32 matches FPMulAdd" {
    try expectVectors(format.single, &vectors.fma32);
}

test "VFMS, VFNMA and VFNMS .F32 match FPMulAdd with FPNeg" {
    try expectVectors(format.single, &vectors.others32);
}

test "the double-precision forms match" {
    try expectVectors(format.double, &vectors.all64);
}

test "every vector is counted in covered" {
    const total = vectors.fma32.len + vectors.others32.len + vectors.all64.len;
    try std.testing.expectEqual(total, vectors.covered.len);
}
