//! FPSCR, the floating-point status and control register, laid out as the
//! Arm ARM (DDI0553, "FPSCR") gives it for Armv8.1-M with MVE: the cumulative
//! exception flags in the low byte, LTPSIZE for tail predication, the
//! half-precision and single/double flush-to-zero controls, the rounding mode,
//! default NaN, alternative half precision, QC, and the NZCV compare flags.
//!
//! Field order is least significant bit first, so `@bitCast` to and from the
//! u32 VMRS and VMSR move is the register exactly.

const std = @import("std");

/// FPSCR.RMode, the rounding mode the arithmetic uses unless an instruction
/// names its own.
pub const RMode = enum(u2) {
    /// Round to nearest, ties to even (RN).
    nearest = 0b00,
    /// Round towards plus infinity (RP).
    plus_inf = 0b01,
    /// Round towards minus infinity (RM).
    minus_inf = 0b10,
    /// Round towards zero (RZ).
    zero = 0b11,
};

pub const Fpscr = packed struct(u32) {
    /// Invalid operation, cumulative.
    ioc: u1 = 0,
    /// Division by zero, cumulative.
    dzc: u1 = 0,
    /// Overflow, cumulative.
    ofc: u1 = 0,
    /// Underflow, cumulative.
    ufc: u1 = 0,
    /// Inexact, cumulative.
    ixc: u1 = 0,
    _res5: u2 = 0,
    /// Input denormal, cumulative.
    idc: u1 = 0,
    _res8: u8 = 0,
    /// Tail-predication element size for low-overhead loops.
    ltpsize: u3 = 0b100,
    /// Flush-to-zero for half precision.
    fz16: u1 = 0,
    _res20: u2 = 0,
    rmode: RMode = .nearest,
    /// Flush-to-zero for single and double precision.
    fz: u1 = 0,
    /// Default NaN: NaN results are the default NaN, not a propagated input.
    dn: u1 = 0,
    /// Alternative half-precision format.
    ahp: u1 = 0,
    /// Cumulative saturation, set by saturating MVE operations.
    qc: u1 = 0,
    v: u1 = 0,
    c: u1 = 0,
    z: u1 = 0,
    n: u1 = 0,

    /// The register as VMRS reads it.
    pub fn bits(self: Fpscr) u32 {
        return @bitCast(self);
    }

    /// What VMRS APSR_nzcv, FPSCR copies into the APSR: N, Z, C and V in
    /// bits 31-28, the rest of the APSR value it returns zero.
    pub fn apsrNzcv(self: Fpscr) u32 {
        return self.bits() & 0xF000_0000;
    }

    /// Whether flush-to-zero applies to an operand or result of `width`
    /// bits: FZ16 for half precision, FZ for single and double.
    pub fn flushes(self: Fpscr, comptime width: u16) bool {
        return (if (width == 16) self.fz16 else self.fz) == 1;
    }

    /// The register as VMSR writes it, reserved bits read back as zero.
    pub fn fromBits(value: u32) Fpscr {
        return @bitCast(value & mask.writable);
    }
};

pub const mask = struct {
    /// Every bit FPSCR implements: the flags, LTPSIZE, FZ16, RMode, FZ, DN,
    /// AHP, QC and NZCV. Bits 5-6, 8-15 and 20-21 are reserved.
    pub const writable: u32 = 0xFFCF_009F;
    /// The cumulative exception flags, IOC to IXC and IDC.
    pub const cumulative: u32 = 0x0000_009F;
};

const fpscr = @This();

const test_Fpscr = fpscr.Fpscr;

test "each field sits on the bit the Arm ARM gives it" {
    try std.testing.expectEqual(@as(u32, 1 << 0), (test_Fpscr{ .ltpsize = 0, .ioc = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 4), (test_Fpscr{ .ltpsize = 0, .ixc = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 7), (test_Fpscr{ .ltpsize = 0, .idc = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 19), (test_Fpscr{ .ltpsize = 0, .fz16 = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 0b11 << 22), (test_Fpscr{ .ltpsize = 0, .rmode = .zero }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 24), (test_Fpscr{ .ltpsize = 0, .fz = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 25), (test_Fpscr{ .ltpsize = 0, .dn = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 26), (test_Fpscr{ .ltpsize = 0, .ahp = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 27), (test_Fpscr{ .ltpsize = 0, .qc = 1 }).bits());
    try std.testing.expectEqual(@as(u32, 1 << 31), (test_Fpscr{ .ltpsize = 0, .n = 1 }).bits());
}

test "the default value has LTPSIZE 4, no tail predication, and nothing else set" {
    try std.testing.expectEqual(@as(u32, 0x0004_0000), (test_Fpscr{}).bits());
}

test "a write keeps every implemented bit and drops the reserved ones" {
    const all = test_Fpscr.fromBits(0xFFFF_FFFF);
    try std.testing.expectEqual(fpscr.mask.writable, all.bits());
    try std.testing.expectEqual(fpscr.RMode.zero, all.rmode);
    try std.testing.expectEqual(@as(u32, 0), test_Fpscr.fromBits(0x0030_FF60).bits());
}

test "rounding mode reads back from bits 22 and 23" {
    try std.testing.expectEqual(fpscr.RMode.plus_inf, test_Fpscr.fromBits(0b01 << 22).rmode);
    try std.testing.expectEqual(fpscr.RMode.minus_inf, test_Fpscr.fromBits(0b10 << 22).rmode);
}

test "flushes picks FZ16 for half precision and FZ otherwise" {
    const half_only: test_Fpscr = .{ .fz16 = 1 };
    try std.testing.expect(half_only.flushes(16));
    try std.testing.expect(!half_only.flushes(32));
    const single_only: test_Fpscr = .{ .fz = 1 };
    try std.testing.expect(!single_only.flushes(16));
    try std.testing.expect(single_only.flushes(64));
}
