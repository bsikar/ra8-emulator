//! The dual halfword multiplies (T1): SMLAD/SMUAD on 0xFB20 and SMLSD/SMUSD
//! on 0xFB40. Both multiply the matching signed halfwords of Rn and Rm (Rm's
//! halves swapped when X is set), then add (SMLAD) or subtract (SMLSD) the
//! two products and add Ra. Ra = 1111 selects SMUAD/SMUSD. Q is set when the
//! 64-bit sum does not fit in 32 signed bits (SMUSD never can overflow).
//!
//! Left unclaimed: SP or PC in Rd, Rn or Rm and Ra = SP (UNPREDICTABLE), and
//! nonzero hw2[7:5].
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const xpsr_bits = @import("../../regs.zig").xpsr_bits;

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const smlad: u16 = 0xFB20;
    pub const smlsd: u16 = 0xFB40;
    pub const hw2_zero: u16 = 0x00E0;
    pub const x_bit: u16 = 0x0010;
    pub const no_ra: u4 = 15;
};

pub const group: op.Group = .{ .name = "dsp_dual", .decode = decode };

pub const Fields = struct {
    subtract: bool,
    swap: bool,
    rn: u4,
    ra: u4,
    rd: u4,
    rm: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_zero != 0) return null;
        const subtract = switch (instr.hw1 & encodings.mask) {
            encodings.smlad => false,
            encodings.smlsd => true,
            else => return null,
        };
        return .{
            .subtract = subtract,
            .swap = instr.hw2 & encodings.x_bit != 0,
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

/// Rd for `f` given Rn, Rm and the accumulator (null for SMUAD/SMUSD).
pub fn result(f: Fields, rn: u32, rm: u32, ra: ?u32) Result {
    const acc: i64 = if (ra) |a| @as(i32, @bitCast(a)) else 0;
    const p1 = half(rn, false) * half(rm, f.swap);
    const p2 = half(rn, true) * half(rm, !f.swap);
    const sum = (if (f.subtract) p1 - p2 else p1 + p2) + acc;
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

const dsp_dual = @This();

const test_xpsr_bits = chip_root.core.cpu.regs.xpsr_bits;

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs the op with r1 = rn, r2 = rm, r3 = ra; returns r0 and Q.
fn run(hw1: u16, hw2: u16, rn: u32, rm: u32, ra: u32) !struct { u32, bool } {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = rn;
    cpu.regs.low[2] = rm;
    cpu.regs.low[3] = ra;
    const t_exec = dsp_dual.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(&cpu, wide(hw1, hw2));
    return .{ cpu.regs.low[0], cpu.regs.xpsr & test_xpsr_bits.q != 0 };
}

fn expectRun(hw1: u16, hw2: u16, rn: u32, rm: u32, ra: u32, value: u32, q: bool) !void {
    const got = try run(hw1, hw2, rn, rm, ra);
    try std.testing.expectEqual(value, got[0]);
    try std.testing.expectEqual(q, got[1]);
}

test "smuad and smuadx add the two products" {
    // rn = (3, 2), rm = (5, 7): 2*7 + 3*5 = 29; swapped: 2*5 + 3*7 = 31
    try expectRun(0xFB21, 0xF002, 0x0003_0002, 0x0005_0007, 0, 29, false);
    try expectRun(0xFB21, 0xF012, 0x0003_0002, 0x0005_0007, 0, 31, false);
}

test "smuad sets Q when both products are 0x8000 squared" {
    try expectRun(0xFB21, 0xF002, 0x8000_8000, 0x8000_8000, 0, 0x8000_0000, true);
}

test "smlad adds Ra" {
    try expectRun(0xFB21, 0x3002, 0x0003_0002, 0x0005_0007, 100, 129, false);
    try expectRun(0xFB21, 0x3002, 0x0000_0001, 0x0000_0001, 0x7FFF_FFFF, 0x8000_0000, true);
}

test "smusd and smlsdx subtract the top product" {
    // 2*7 - 3*5 = -1
    try expectRun(0xFB41, 0xF002, 0x0003_0002, 0x0005_0007, 0, 0xFFFF_FFFF, false);
    // swapped: 2*5 - 3*7 = -11, plus 20
    try expectRun(0xFB41, 0x3012, 0x0003_0002, 0x0005_0007, 20, 9, false);
}

test "reserved bits, sp/pc and Ra = SP stay unclaimed" {
    try std.testing.expect(dsp_dual.group.decode(wide(0xFB21, 0xF022)) == null); // hw2[5]
    try std.testing.expect(dsp_dual.group.decode(wide(0xFB2D, 0xF002)) == null); // Rn = SP
    try std.testing.expect(dsp_dual.group.decode(wide(0xFB41, 0xFF02)) == null); // Rd = PC
    try std.testing.expect(dsp_dual.group.decode(wide(0xFB41, 0xD002)) == null); // Ra = SP
    try std.testing.expect(dsp_dual.group.decode(wide(0xFB31, 0xF002)) == null); // SMLAW row
}
