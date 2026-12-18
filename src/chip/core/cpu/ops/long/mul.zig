//! The 64-bit multiplies (T1): SMULL, UMULL, SMLAL and UMLAL. RdHi:RdLo =
//! Rn * Rm, or that product added to RdHi:RdLo. None of them touch the flags.
//!
//! SP or PC in any register field, or RdHi == RdLo, is UNPREDICTABLE and left
//! unclaimed. UMAAL and the DSP SMLAL<x><y>/SMLALD/SMLSLD forms have other
//! hw2[7:4] values and stay out too.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const smull: u16 = 0xFB80;
    pub const umull: u16 = 0xFBA0;
    pub const smlal: u16 = 0xFBC0;
    pub const umlal: u16 = 0xFBE0;
    /// hw2[7:4] is zero in all four.
    pub const hw2_op2: u16 = 0x00F0;
};

pub const group: op.Group = .{ .name = "long_mul", .decode = decode };

pub const Fields = struct {
    signed: bool,
    accumulate: bool,
    rn: u4,
    rm: u4,
    rd_lo: u4,
    rd_hi: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_op2 != 0) return null;
        const kind = instr.hw1 & encodings.mask;
        switch (kind) {
            encodings.smull, encodings.umull, encodings.smlal, encodings.umlal => {},
            else => return null,
        }
        return .{
            .signed = kind == encodings.smull or kind == encodings.smlal,
            .accumulate = kind == encodings.smlal or kind == encodings.umlal,
            .rn = @intCast(instr.hw1 & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
            .rd_lo = @intCast(instr.hw2 >> 12),
            .rd_hi = @intCast((instr.hw2 >> 8) & 0xF),
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rn) or spOrPc(f.rm) or spOrPc(f.rd_lo) or spOrPc(f.rd_hi)) return null;
    if (f.rd_lo == f.rd_hi) return null;
    return exec;
}

/// The 64-bit product of two registers, signed or unsigned, as raw bits.
pub fn product(a: u32, b: u32, signed: bool) u64 {
    if (!signed) return @as(u64, a) * @as(u64, b);
    const sa: i64 = @as(i32, @bitCast(a));
    const sb: i64 = @as(i32, @bitCast(b));
    return @bitCast(sa * sb);
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    var result = product(cpu.regs.get(f.rn), cpu.regs.get(f.rm), f.signed);
    if (f.accumulate) {
        const acc = (@as(u64, cpu.regs.get(f.rd_hi)) << 32) | cpu.regs.get(f.rd_lo);
        result +%= acc;
    }
    cpu.regs.set(f.rd_lo, @truncate(result));
    cpu.regs.set(f.rd_hi, @truncate(result >> 32));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const long_mul = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const t_exec = long_mul.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(cpu, wide(hw1, hw2));
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
}

test "umull r2, r3, r2, r3 is the threadx_blink encoding and keeps the flags" {
    var cpu = fresh();
    cpu.regs.low[2] = 0xFFFF_FFFF;
    cpu.regs.low[3] = 0x0000_0010;
    try run(&cpu, 0xFBA2, 0x2303);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF0), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0x0000_000F), cpu.regs.low[3]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb, cpu.regs.xpsr);
}

test "smull sign-extends both operands" {
    var cpu = fresh();
    cpu.regs.low[2] = 0xFFFF_FFFE; // -2
    cpu.regs.low[3] = 3;
    try run(&cpu, 0xFB82, 0x0103); // smull r0, r1, r2, r3
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFA), cpu.regs.low[0]);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[1]);
}

test "umlal and smlal add into RdHi:RdLo with a carry across the halves" {
    var cpu = fresh();
    cpu.regs.low[0] = 0xFFFF_FFFF;
    cpu.regs.low[1] = 1;
    cpu.regs.low[2] = 1;
    cpu.regs.low[3] = 1;
    try run(&cpu, 0xFBE2, 0x0103); // umlal r0, r1, r2, r3
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[0]);
    try std.testing.expectEqual(@as(u32, 2), cpu.regs.low[1]);
    cpu.regs.low[2] = 0xFFFF_FFFF; // -1
    try run(&cpu, 0xFBC2, 0x0103); // smlal: 2:0 + -1
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[0]);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[1]);
}

test "unpredictable fields, divides and umaal stay unclaimed" {
    try std.testing.expect(long_mul.group.decode(wide(0xFBA2, 0x2203)) == null); // RdHi == RdLo
    try std.testing.expect(long_mul.group.decode(wide(0xFBAD, 0x2303)) == null);
    try std.testing.expect(long_mul.group.decode(wide(0xFBA2, 0xD303)) == null);
    try std.testing.expect(long_mul.group.decode(wide(0xFBA2, 0x230F)) == null);
    try std.testing.expect(long_mul.group.decode(wide(0xFBB2, 0xF3F3)) == null); // UDIV
    try std.testing.expect(long_mul.group.decode(wide(0xFBE2, 0x2363)) == null); // UMAAL
}
