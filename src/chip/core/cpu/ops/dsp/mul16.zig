//! The halfword multiplies (T1): SMLA<x><y>/SMUL<x><y> on 0xFB10 and
//! SMLAW<y>/SMULW<y> on 0xFB30. Ra = 1111 selects the non-accumulating form.
//!
//! SMLA<x><y>: Rd = Rn.x * Rm.y + Ra, Q set when the sum overflows 32 bits.
//! SMLAW<y>: Rd = (Rn * Rm.y + (Ra << 16))[47:16], Q set on the same kind of
//! overflow. x and y pick the bottom (0) or top (1) signed halfword.
//!
//! Left unclaimed: SP or PC in Rd, Rn or Rm and Ra = SP (UNPREDICTABLE), and
//! nonzero hw2[7:6] (0xFB10) or hw2[7:5] (0xFB30).
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const xpsr_bits = @import("../../regs.zig").xpsr_bits;

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const smla_xy: u16 = 0xFB10;
    pub const smlaw_y: u16 = 0xFB30;
    pub const xy_zero: u16 = 0x00C0;
    pub const w_zero: u16 = 0x00E0;
    pub const n_bit: u16 = 0x0020;
    pub const m_bit: u16 = 0x0010;
    pub const no_ra: u4 = 15;
};

pub const group: op.Group = .{ .name = "dsp_mul16", .decode = decode };

pub const Fields = struct {
    wide: bool,
    top_n: bool,
    top_m: bool,
    rn: u4,
    ra: u4,
    rd: u4,
    rm: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4) return null;
        const wide = switch (instr.hw1 & encodings.mask) {
            encodings.smla_xy => false,
            encodings.smlaw_y => true,
            else => return null,
        };
        const zero = if (wide) encodings.w_zero else encodings.xy_zero;
        if (instr.hw2 & zero != 0) return null;
        return .{
            .wide = wide,
            .top_n = !wide and instr.hw2 & encodings.n_bit != 0,
            .top_m = instr.hw2 & encodings.m_bit != 0,
            .rn = @intCast(instr.hw1 & 0xF),
            .ra = @intCast(instr.hw2 >> 12),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
        };
    }
};

pub const Result = struct { value: u32, overflow: bool };

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rd) or spOrPc(f.rn) or spOrPc(f.rm) or f.ra == 13) return null;
    return exec;
}

fn half(v: u32, top: bool) i64 {
    const h: u16 = @truncate(if (top) v >> 16 else v);
    return @as(i16, @bitCast(h));
}

/// Rd for `f` given Rn, Rm and the accumulator (null for the SMUL forms).
pub fn result(f: Fields, rn: u32, rm: u32, ra: ?u32) Result {
    const acc: i64 = if (ra) |a| @as(i32, @bitCast(a)) else 0;
    const m = half(rm, f.top_m);
    const sum: i64 = if (f.wide)
        (@as(i64, @as(i32, @bitCast(rn))) * m + (acc << 16)) >> 16
    else
        half(rn, f.top_n) * m + acc;
    const low: u32 = @truncate(@as(u64, @bitCast(sum)));
    return .{ .value = low, .overflow = sum != @as(i32, @bitCast(low)) };
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const ra: ?u32 = if (f.ra == encodings.no_ra) null else cpu.regs.get(f.ra);
    const r = result(f, cpu.regs.get(f.rn), cpu.regs.get(f.rm), ra);
    cpu.regs.set(f.rd, r.value);
    if (r.overflow) cpu.regs.xpsr |= xpsr_bits.q;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const dsp_mul16 = @This();

const test_xpsr_bits = chip_root.core.cpu.regs.xpsr_bits;

fn test_wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs the op with r1 = rn, r2 = rm, r3 = ra; returns r0 and Q.
fn run(hw1: u16, hw2: u16, rn: u32, rm: u32, ra: u32) !struct { u32, bool } {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = rn;
    cpu.regs.low[2] = rm;
    cpu.regs.low[3] = ra;
    const t_exec = dsp_mul16.group.decode(test_wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(&cpu, test_wide(hw1, hw2));
    return .{ cpu.regs.low[0], cpu.regs.xpsr & test_xpsr_bits.q != 0 };
}

fn expectRun(hw1: u16, hw2: u16, rn: u32, rm: u32, ra: u32, value: u32, q: bool) !void {
    const got = try run(hw1, hw2, rn, rm, ra);
    try std.testing.expectEqual(value, got[0]);
    try std.testing.expectEqual(q, got[1]);
}

test "smulbb, smultb and smulbt pick signed halfwords" {
    try expectRun(0xFB11, 0xF002, 0x0005_FFFE, 0x0000_0003, 0, 0xFFFF_FFFA, false); // bb: -2*3
    try expectRun(0xFB11, 0xF022, 0x0005_FFFE, 0x0000_0003, 0, 15, false); // tb: 5*3
    try expectRun(0xFB11, 0xF012, 0x0000_0004, 0xFFFF_0000, 0, 0xFFFF_FFFC, false); // bt: 4*-1
}

test "smlabb adds Ra and sets Q on overflow" {
    try expectRun(0xFB11, 0x3002, 2, 3, 10, 16, false);
    try expectRun(0xFB11, 0x3002, 1, 1, 0x7FFF_FFFF, 0x8000_0000, true);
}

test "smulwb and smlawt keep bits 47:16" {
    try expectRun(0xFB31, 0xF002, 0x0001_0000, 0x0000_0003, 0, 3, false);
    try expectRun(0xFB31, 0x3012, 0x0002_0000, 0x0004_0000, 0x0000_0001, 0x0000_0009, false);
    try expectRun(0xFB31, 0x3002, 0x7FFF_FFFF, 0x0000_7FFF, 0x7FFF_FFFF, 0xBFFF_7FFE, true);
}

test "reserved bits, sp/pc and Ra = SP stay unclaimed" {
    try std.testing.expect(dsp_mul16.group.decode(test_wide(0xFB11, 0xF042)) == null); // hw2[6]
    try std.testing.expect(dsp_mul16.group.decode(test_wide(0xFB31, 0xF022)) == null); // hw2[5] on W
    try std.testing.expect(dsp_mul16.group.decode(test_wide(0xFB1D, 0xF002)) == null); // Rn = SP
    try std.testing.expect(dsp_mul16.group.decode(test_wide(0xFB11, 0xFF02)) == null); // Rd = PC
    try std.testing.expect(dsp_mul16.group.decode(test_wide(0xFB11, 0xD002)) == null); // Ra = SP
}
