//! SSAT16 and USAT16 (T1): each halfword of Rn saturated on its own. SSAT16
//! clamps to a signed range of sat_imm + 1 bits, USAT16 to an unsigned range
//! of sat_imm bits. Any clamp sets APSR.Q. These are the "ASR #0" rows that
//! ops/saturate.zig leaves.
//!
//! Left unclaimed: SP or PC in Rd or Rn (UNPREDICTABLE), and any set bit in
//! hw2[15], imm3, imm2 or hw2[5:4].
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const xpsr_bits = @import("../regs.zig").xpsr_bits;

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const ssat16: u16 = 0xF320;
    pub const usat16: u16 = 0xF3A0;
    /// hw2 bits that must be zero: [15], imm3 [14:12], imm2 [7:6], [5:4].
    pub const hw2_zero: u16 = 0xF0F0;
};

pub const group: op.Group = .{ .name = "sat16", .decode = decode };

pub const Fields = struct {
    signed: bool,
    rn: u4,
    rd: u4,
    sat_imm: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_zero != 0) return null;
        const signed = switch (instr.hw1 & encodings.mask) {
            encodings.ssat16 => true,
            encodings.usat16 => false,
            else => return null,
        };
        return .{
            .signed = signed,
            .rn = @intCast(instr.hw1 & 0xF),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .sat_imm = @intCast(instr.hw2 & 0xF),
        };
    }
};

pub const Result = struct { value: u32, clamped: bool };

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rd) or spOrPc(f.rn)) return null;
    return exec;
}

fn clampHalf(f: Fields, half: u16) struct { u16, bool } {
    const v: i32 = @as(i16, @bitCast(half));
    const lo: i32 = if (f.signed) -(@as(i32, 1) << f.sat_imm) else 0;
    const hi: i32 = (@as(i32, 1) << f.sat_imm) - 1;
    const c = @max(lo, @min(hi, v));
    return .{ @truncate(@as(u32, @bitCast(c))), c != v };
}

/// Rd for `f` with Rn = `rn`.
pub fn result(f: Fields, rn: u32) Result {
    const lo = clampHalf(f, @truncate(rn));
    const hi = clampHalf(f, @truncate(rn >> 16));
    return .{ .value = (@as(u32, hi[0]) << 16) | lo[0], .clamped = lo[1] or hi[1] };
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const r = result(f, cpu.regs.get(f.rn));
    cpu.regs.set(f.rd, r.value);
    if (r.clamped) cpu.regs.xpsr |= xpsr_bits.q;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const sat16 = @This();

const test_xpsr_bits = chip_root.core.cpu.regs.xpsr_bits;

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs r0 = op(r1) and returns r0 and whether Q is set.
fn run(hw1: u16, hw2: u16, rn: u32) !struct { u32, bool } {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = rn;
    const t_exec = sat16.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(&cpu, wide(hw1, hw2));
    return .{ cpu.regs.low[0], cpu.regs.xpsr & test_xpsr_bits.q != 0 };
}

fn expectRun(hw1: u16, hw2: u16, rn: u32, value: u32, q: bool) !void {
    const got = try run(hw1, hw2, rn);
    try std.testing.expectEqual(value, got[0]);
    try std.testing.expectEqual(q, got[1]);
}

test "ssat16 r0, #8, r1 clamps each halfword to -128..127" {
    try expectRun(0xF321, 0x0007, 0x0012_FFF0, 0x0012_FFF0, false);
    try expectRun(0xF321, 0x0007, 0x0200_FE00, 0x007F_FF80, true);
}

test "usat16 r0, #8, r1 clamps each halfword to 0..255" {
    try expectRun(0xF3A1, 0x0008, 0x0012_00F0, 0x0012_00F0, false);
    try expectRun(0xF3A1, 0x0008, 0x0200_FFFF, 0x00FF_0000, true);
}

test "usat16 #0 leaves only zero" {
    try expectRun(0xF3A1, 0x0000, 0x0001_0000, 0x0000_0000, true);
}

test "shifted saturate rows and sp/pc stay unclaimed" {
    try std.testing.expect(sat16.group.decode(wide(0xF321, 0x1007)) == null); // imm3 set
    try std.testing.expect(sat16.group.decode(wide(0xF321, 0x0047)) == null); // imm2 set
    try std.testing.expect(sat16.group.decode(wide(0xF321, 0x0017)) == null); // hw2[4]
    try std.testing.expect(sat16.group.decode(wide(0xF32D, 0x0007)) == null); // Rn = SP
    try std.testing.expect(sat16.group.decode(wide(0xF321, 0x0F07)) == null); // Rd = PC
    try std.testing.expect(sat16.group.decode(wide(0xF301, 0x0007)) == null); // SSAT LSL
}
