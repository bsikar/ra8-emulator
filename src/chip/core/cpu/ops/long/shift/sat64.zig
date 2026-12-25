//! Armv8.1-M 64-bit saturating and rounding long shifts (T1): UQSHLL,
//! URSHRL, SRSHRL and SQSHLL by an immediate, UQRSHLL and SQRSHRL by a
//! register, the register forms saturating at 64 or 48 bits.
//!
//! The RdaHi:RdaLo pair is the same even/odd pair as LSLL (long_shift.zig);
//! what sets these apart is hw1 bit 0:
//!   imm: hw1 = 1110 1010 0101 RdaLo[3:1] 1
//!        hw2 = 0 imm3 RdaHi[3:1] 1 imm2 type 1111
//!        type 00 UQSHLL, 01 URSHRL, 10 SRSHRL, 11 SQSHLL; imm3:imm2 0 is 32
//!   reg: hw1 = 1110 1010 0101 RdaLo[3:1] 1
//!        hw2 = Rm RdaHi[3:1] 1 sat 0 type 1101
//!        type 00 UQRSHLL, 10 SQRSHRL; sat set saturates at 48 bits
//! The register amount is the signed Rm[7:0]. Rounding is half up, a
//! saturating clamp sets APSR.Q, and a 48-bit result is zero- or
//! sign-extended into the pair. RdaHi = 0b1111 is the single-register
//! space (long_shift_sat.zig).
//!
//! Claimed ahead of ORRS like the other long shifts (RA8EMU-138).
//! Left unclaimed: RdaHi of SP, hw2 bit 15 in the immediate form, hw2 bit 6
//! or type 01 and 11 in the register form, and Rm of SP, PC, RdaLo or
//! RdaHi.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");
const xpsr_bits = @import("../../../regs.zig").xpsr_bits;

const chip_root = @import("../../../../../root.zig");

pub const Kind = enum { uqshll, urshrl, srshrl, sqshll, uqrshll, sqrshrl };

pub const Fields = struct {
    lo: u4,
    hi: u4,
    kind: Kind,
    /// The immediate, 1 to 32; zero for the register forms.
    amount: u6 = 0,
    /// The amount register of the register forms.
    rm: ?u4 = null,
    /// Where the register forms saturate: 64 or 48.
    bits: u7 = 64,
};

pub const Result = struct { value: u64, saturated: bool = false };

pub const group: op.Group = .{ .name = "long_shift_sat64", .decode = decode, .oracle = true };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4) return null;
    if (instr.hw1 & 0xFFF1 != 0xEA51) return null;
    if (instr.hw2 & 0x0100 == 0) return null;
    const lo: u4 = @intCast(instr.hw1 & 0xE);
    const hi: u4 = @intCast((instr.hw2 >> 8) & 0xF);
    if (hi == 15 or hi == 13) return null;
    const kind_bits = (instr.hw2 >> 4) & 0x3;
    if (instr.hw2 & 0x000F == 0xF) {
        if (instr.hw2 & 0x8000 != 0) return null;
        const imm: u6 = @intCast((((instr.hw2 >> 12) & 0x7) << 2) | ((instr.hw2 >> 6) & 0x3));
        const kinds = [_]Kind{ .uqshll, .urshrl, .srshrl, .sqshll };
        return .{ .lo = lo, .hi = hi, .kind = kinds[kind_bits], .amount = if (imm == 0) 32 else imm };
    }
    if (instr.hw2 & 0x004F != 0x000D) return null;
    const kind: Kind = switch (kind_bits) {
        0b00 => .uqrshll,
        0b10 => .sqrshrl,
        else => return null,
    };
    const rm: u4 = @intCast(instr.hw2 >> 12);
    if (rm == 13 or rm == 15 or rm == lo or rm == hi) return null;
    const bits: u7 = if (instr.hw2 & 0x0080 != 0) 48 else 64;
    return .{ .lo = lo, .hi = hi, .kind = kind, .rm = rm, .bits = bits };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

fn lowMask(bits: u7) u64 {
    return if (bits >= 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(bits)) - 1;
}

fn signExtend(value: i64, bits: u7) i64 {
    if (bits >= 64) return value;
    const pad: u6 = @intCast(64 - @as(u8, bits));
    const shifted: i64 = @bitCast(@as(u64, @bitCast(value)) << pad);
    return shifted >> pad;
}

/// `src` shifted left by `shift` as an unsigned value, saturating to
/// `bits`; a negative `shift` goes right, rounding when `round` is set.
fn unsignedShift(src: u64, shift: i16, round: bool, bits: u7) Result {
    const width: i16 = bits;
    const mask = lowMask(bits);
    if (shift <= -64 - @as(i16, @intFromBool(round))) return .{ .value = 0 };
    if (shift < 0) {
        const val = if (round) blk: {
            const s = src >> @as(u6, @intCast(-shift - 1));
            break :blk (s >> 1) + (s & 1);
        } else src >> @as(u6, @intCast(-shift));
        if (val & mask == val) return .{ .value = val };
    } else if (shift < width) {
        const n: u6 = @intCast(shift);
        const ext = (src << n) & mask;
        if (ext >> n == src) return .{ .value = ext };
    } else if (src == 0) return .{ .value = 0 };
    return .{ .value = mask, .saturated = true };
}

/// The signed counterpart of unsignedShift: saturates to the signed range
/// of `bits` and returns the result sign-extended to 64 bits.
fn signedShift(src: i64, shift: i16, round: bool, bits: u7) Result {
    const width: i16 = bits;
    if (shift <= -64) return .{ .value = if (round) 0 else @bitCast(src >> 63) };
    if (shift < 0) {
        const val = if (round) blk: {
            const s = src >> @as(u6, @intCast(-shift - 1));
            break :blk (s >> 1) + (s & 1);
        } else src >> @as(u6, @intCast(-shift));
        if (signExtend(val, bits) == val) return .{ .value = @bitCast(val) };
    } else if (shift < width) {
        const n: u6 = @intCast(shift);
        const ext = signExtend(@bitCast(@as(u64, @bitCast(src)) << n), bits);
        if (ext >> n == src) return .{ .value = @bitCast(ext) };
    } else if (src == 0) return .{ .value = 0 };
    const top = lowMask(bits - 1);
    return .{ .value = if (src >= 0) top else ~top, .saturated = true };
}

/// What the instruction leaves in the pair, given the pair and, for the
/// register forms, the value of Rm.
pub fn compute(f: Fields, src: u64, rm_value: u32) Result {
    const amount: i16 = f.amount;
    const by: i16 = @as(i8, @bitCast(@as(u8, @truncate(rm_value))));
    const signed: i64 = @bitCast(src);
    return switch (f.kind) {
        .uqshll => unsignedShift(src, amount, false, 64),
        .urshrl => unsignedShift(src, -amount, true, 64),
        .srshrl => signedShift(signed, -amount, true, 64),
        .sqshll => signedShift(signed, amount, false, 64),
        .uqrshll => unsignedShift(src, by, true, f.bits),
        .sqrshrl => signedShift(signed, -by, true, f.bits),
    };
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const src = (@as(u64, cpu.regs.get(f.hi)) << 32) | cpu.regs.get(f.lo);
    const rm_value = if (f.rm) |m| cpu.regs.get(m) else 0;
    const r = compute(f, src, rm_value);
    cpu.regs.set(f.lo, @truncate(r.value));
    cpu.regs.set(f.hi, @truncate(r.value >> 32));
    if (r.saturated) cpu.regs.xpsr |= xpsr_bits.q;
}

const chip_self = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const sat = @This();

const table = chip_root.core.cpu.ops.table;

const q_bit: u32 = 1 << 27;

const test_hw1: u16 = 0xEA53;

const uqshll5: u16 = 0x134F;

const urshrl5: u16 = 0x135F;

const srshrl5: u16 = 0x136F;

const sqshll5: u16 = 0x137F;

const urshrl32: u16 = 0x031F;

const urshrl1: u16 = 0x035F;

const srshrl32: u16 = 0x032F;

const uqrshll64: u16 = 0x430D;

const sqrshrl64: u16 = 0x432D;

const uqrshll48: u16 = 0x438D;

const sqrshrl48: u16 = 0x43AD;

const min64: u64 = 0x8000_0000_0000_0000;

const max64: u64 = 0x7FFF_FFFF_FFFF_FFFF;

const all: u64 = ~@as(u64, 0);

fn wide(first: u16, second: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = first, .hw2 = second, .size = 4 };
}

/// Runs the op on r2:r3 with r4 = `amount` from a clear Q; checks r4 and
/// the other xPSR bits are untouched, then checks the pair and Q.
fn expectRun(hw2: u16, value: u64, amount: u32, want: u64, want_q: bool) !void {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(2, @truncate(value));
    cpu.regs.set(3, @truncate(value >> 32));
    cpu.regs.set(4, amount);
    cpu.regs.xpsr = 0xF100_0000;
    const instr = wide(test_hw1, hw2);
    const t_exec = sat.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0xF100_0000), cpu.regs.xpsr & ~q_bit);
    try std.testing.expectEqual(amount, cpu.regs.get(4));
    const got = (@as(u64, cpu.regs.get(3)) << 32) | cpu.regs.get(2);
    try std.testing.expectEqual(want, got);
    try std.testing.expectEqual(want_q, cpu.regs.xpsr & q_bit != 0);
}

test "the immediate forms decode the pair, the kind and the amount" {
    const f = sat.fields(wide(test_hw1, uqshll5)).?;
    try std.testing.expectEqual(@as(u4, 2), f.lo);
    try std.testing.expectEqual(@as(u4, 3), f.hi);
    try std.testing.expectEqual(sat.Kind.uqshll, f.kind);
    try std.testing.expectEqual(@as(u6, 5), f.amount);
    try std.testing.expectEqual(sat.Kind.urshrl, sat.fields(wide(test_hw1, urshrl5)).?.kind);
    try std.testing.expectEqual(sat.Kind.srshrl, sat.fields(wide(test_hw1, srshrl5)).?.kind);
    try std.testing.expectEqual(sat.Kind.sqshll, sat.fields(wide(test_hw1, sqshll5)).?.kind);
    try std.testing.expectEqual(@as(u6, 32), sat.fields(wide(test_hw1, urshrl32)).?.amount);
    try std.testing.expectEqual(@as(u6, 1), sat.fields(wide(test_hw1, urshrl1)).?.amount);
}

test "the register forms decode Rm and where they saturate" {
    const f = sat.fields(wide(test_hw1, uqrshll64)).?;
    try std.testing.expectEqual(sat.Kind.uqrshll, f.kind);
    try std.testing.expectEqual(@as(?u4, 4), f.rm);
    try std.testing.expectEqual(@as(u7, 64), f.bits);
    try std.testing.expectEqual(@as(u7, 48), sat.fields(wide(test_hw1, uqrshll48)).?.bits);
    try std.testing.expectEqual(sat.Kind.sqrshrl, sat.fields(wide(test_hw1, sqrshrl48)).?.kind);
    try std.testing.expectEqual(@as(u7, 64), sat.fields(wide(test_hw1, sqrshrl64)).?.bits);
}

test "uqshll and sqshll saturate and set Q" {
    try expectRun(uqshll5, 0x1_0000_0000, 0, 0x20_0000_0000, false);
    try expectRun(uqshll5, 0x0800_0000_0000_0000, 0, all, true);
    try expectRun(sqshll5, all, 0, all - 31, false); // -1 << 5 = -32
    try expectRun(sqshll5, 0x0400_0000_0000_0000, 0, max64, true);
    try expectRun(sqshll5, 0xF800_0000_0000_0000, 0, min64, true);
}

test "urshrl and srshrl round half up and never saturate" {
    try expectRun(urshrl5, 0x30, 0, 2, false);
    try expectRun(urshrl5, 0x2F, 0, 1, false);
    try expectRun(urshrl32, 0x8000_0000, 0, 1, false);
    try expectRun(urshrl32, 0x7FFF_FFFF, 0, 0, false);
    try expectRun(urshrl1, all, 0, min64, false);
    try expectRun(srshrl5, 0xFFFF_FFFF_FFFF_FFD0, 0, all, false); // -1.5 to -1
    try expectRun(srshrl32, 0xFFFF_FFFF_8000_0000, 0, 0, false); // -0.5 to 0
}

test "uqrshll at 64 bits goes left saturating and right rounding" {
    try expectRun(uqrshll64, 0x1000_0000_0000_0000, 3, min64, false);
    try expectRun(uqrshll64, 0x1000_0000_0000_0000, 4, all, true);
    try expectRun(uqrshll64, 0x18, 0xFFFF_FFFC, 2, false); // 1.5 to 2
    try expectRun(uqrshll64, min64, 0xC0, 1, false); // -64
    try expectRun(uqrshll64, all, 0xBF, 0, false); // -65
    try expectRun(uqrshll64, 1, 0x0140, all, true); // bottom byte 64
    try expectRun(uqrshll64, 0, 64, 0, false);
}

test "sqrshrl at 64 bits goes right rounding and left saturating" {
    try expectRun(sqrshrl64, 0xFFFF_FFFF_FFFF_FFE8, 4, all, false); // -1.5 to -1
    try expectRun(sqrshrl64, min64, 63, all, false);
    try expectRun(sqrshrl64, min64, 64, 0, false);
    try expectRun(sqrshrl64, 0x0800_0000_0000_0000, 0xFFFF_FFFC, max64, true);
    try expectRun(sqrshrl64, 0xFFFF_FFFF_FFFF_FFFB, 0x80, min64, true); // left 128
}

test "the 48-bit forms saturate at 48 bits and extend into the pair" {
    try expectRun(uqrshll48, 0x1000_0000_0000, 3, 0x8000_0000_0000, false);
    try expectRun(uqrshll48, 0x1000_0000_0000, 4, 0xFFFF_FFFF_FFFF, true);
    try expectRun(uqrshll48, 1 << 60, 0xFFFF_FFFC, 0xFFFF_FFFF_FFFF, true);
    try expectRun(uqrshll48, 0x8000_0000_0000, 0xD0, 1, false); // -48
    try expectRun(uqrshll48, all, 0xCF, 0x8000, false); // -49 on 64-bit all-ones
    try expectRun(uqrshll48, min64, 0xC0, 1, false); // -64
    try expectRun(uqrshll48, all, 0xBF, 0, false); // -65
    try expectRun(sqrshrl48, 0x4000_0000_0000, 0xFF, 0x7FFF_FFFF_FFFF, true);
    try expectRun(sqrshrl48, 0xFFFF_C000_0000_0000, 0xFF, 0xFFFF_8000_0000_0000, false);
    try expectRun(sqrshrl48, 0xFFFF_8000_0000_0000, 0xFF, 0xFFFF_8000_0000_0000, true);
    try expectRun(sqrshrl48, 0xFFFF_FFFF_FFFF_FFE8, 4, all, false);
    try expectRun(sqrshrl48, all, 48, 0, false);
    try expectRun(sqrshrl48, 0x4000_0000_0000_0000, 48, 0x4000, false);
    try expectRun(sqrshrl48, 0x4000_0000_0000_0000, 63, 1, false);
    try expectRun(sqrshrl48, 0x4000_0000_0000_0000, 64, 0, false);
}

test "the forms this group leaves alone" {
    const left = [_][2]u16{
        .{ test_hw1, 0x1D4F }, // RdaHi = SP
        .{ test_hw1, 0x1F4F }, // RdaHi 1111: uqshl r3, #5
        .{ test_hw1, 0x124F }, // hw2 bit 8 clear
        .{ test_hw1, 0x934F }, // hw2 bit 15 set
        .{ test_hw1, 0x431D }, // register type 01
        .{ test_hw1, 0x433D }, // register type 11
        .{ test_hw1, 0x434D }, // register hw2 bit 6 set
        .{ test_hw1, 0xD30D }, // Rm = SP
        .{ test_hw1, 0xF30D }, // Rm = PC
        .{ test_hw1, 0x230D }, // Rm = RdaLo
        .{ test_hw1, 0x330D }, // Rm = RdaHi
        .{ 0xEA52, uqshll5 }, // lsll r2, r3, #5
        .{ 0xEA52, uqrshll64 }, // lsll r2, r3, r4
    };
    for (left) |pair| {
        try std.testing.expect(sat.group.decode(wide(pair[0], pair[1])) == null);
    }
}

test "no earlier group claims these encodings" {
    const mine = [_]u16{ uqshll5, urshrl5, srshrl5, sqshll5, urshrl32, uqrshll64, sqrshrl64, uqrshll48, sqrshrl48 };
    for (mine) |hw2| {
        for (table.groups) |g| {
            if (g.decode(wide(test_hw1, hw2)) == null) continue;
            try std.testing.expectEqualStrings("long_shift_sat64", g.name);
            break;
        }
    }
}

test "the group has a lockstep oracle" {
    try std.testing.expect(sat.group.oracle);
}

test "seam port: uqshll r2, r3, #5 clamps the pair and sets Q" {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
    cpu.regs.low[3] = 0x0800_0000;
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = 0xEA53, .hw2 = 0x134F, .size = 4 };
    const t_exec = chip_self.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[3]);
    try std.testing.expect(cpu.regs.xpsr & (1 << 27) != 0);
}
