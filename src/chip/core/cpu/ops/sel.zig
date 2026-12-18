//! SEL (T1): each byte of Rd comes from Rn when its APSR.GE bit is set and
//! from Rm when it is clear. GE is what the parallel adds and subtracts in
//! ops/parallel.zig leave behind. No flags change.
//!
//! Left unclaimed: SP or PC in Rd, Rn or Rm (UNPREDICTABLE).
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const xpsr_bits = @import("../regs.zig").xpsr_bits;

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const sel: u16 = 0xFAA0;
    /// hw2 with Rd ([11:8]) and Rm ([3:0]) masked out.
    pub const hw2_mask: u16 = 0xF0F0;
    pub const hw2_fixed: u16 = 0xF080;
};

pub const group: op.Group = .{ .name = "sel", .decode = decode };

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.sel) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2_fixed) return null;
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const rd: u4 = @intCast((instr.hw2 >> 8) & 0xF);
    const rm: u4 = @intCast(instr.hw2 & 0xF);
    if (spOrPc(rd) or spOrPc(rn) or spOrPc(rm)) return null;
    return exec;
}

/// Rd for GE bits `ge`, Rn = `n` and Rm = `m`.
pub fn result(ge: u4, n: u32, m: u32) u32 {
    var mask: u32 = 0;
    var i: u3 = 0;
    while (i < 4) : (i += 1) {
        if ((ge >> @intCast(i)) & 1 != 0) mask |= @as(u32, 0xFF) << (@as(u5, i) * 8);
    }
    return (n & mask) | (m & ~mask);
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const ge: u4 = @truncate(cpu.regs.xpsr >> xpsr_bits.ge_shift);
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const rd: u4 = @intCast((instr.hw2 >> 8) & 0xF);
    const rm: u4 = @intCast(instr.hw2 & 0xF);
    cpu.regs.set(rd, result(ge, cpu.regs.get(rn), cpu.regs.get(rm)));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_sel = @This();

const test_xpsr_bits = chip_root.core.cpu.regs.xpsr_bits;

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

test "sel r0, r1, r2 picks bytes by GE" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.xpsr |= 0x5 << test_xpsr_bits.ge_shift;
    cpu.regs.low[1] = 0x1122_3344;
    cpu.regs.low[2] = 0xAABB_CCDD;
    const t_exec = test_sel.group.decode(wide(0xFAA1, 0xF082)) orelse return error.NotClaimed;
    try t_exec(&cpu, wide(0xFAA1, 0xF082));
    try std.testing.expectEqual(@as(u32, 0xAA22_CC44), cpu.regs.low[0]);
}

test "result covers all-set and all-clear GE" {
    try std.testing.expectEqual(@as(u32, 0x1122_3344), test_sel.result(0xF, 0x1122_3344, 0xAABB_CCDD));
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), test_sel.result(0x0, 0x1122_3344, 0xAABB_CCDD));
}

test "sp/pc and other hw2 rows stay unclaimed" {
    try std.testing.expect(test_sel.group.decode(wide(0xFAAD, 0xF082)) == null); // Rn = SP
    try std.testing.expect(test_sel.group.decode(wide(0xFAA1, 0xF08F)) == null); // Rm = PC
    try std.testing.expect(test_sel.group.decode(wide(0xFAA1, 0xF002)) == null); // parallel row
}
