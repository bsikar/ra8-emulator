//! USAD8 and USADA8 (T1): the sum of the four absolute byte differences of
//! Rn and Rm, plus Ra for USADA8. Ra = 1111 selects USAD8.
//!
//! Left unclaimed: SP or PC in Rd, Rn or Rm, and Ra = SP (UNPREDICTABLE).
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const usad8: u16 = 0xFB70;
    /// hw2[7:4] must be zero.
    pub const hw2_op_mask: u16 = 0x00F0;
    /// Ra value that means "no accumulator".
    pub const no_ra: u4 = 15;
};

pub const group: op.Group = .{ .name = "usad8", .decode = decode };

pub const Fields = struct {
    rn: u4,
    ra: u4,
    rd: u4,
    rm: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.usad8) return null;
        if (instr.hw2 & encodings.hw2_op_mask != 0) return null;
        return .{
            .rn = @intCast(instr.hw1 & 0xF),
            .ra = @intCast(instr.hw2 >> 12),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rd) or spOrPc(f.rn) or spOrPc(f.rm) or f.ra == 13) return null;
    return exec;
}

/// Sum of |Rn.byte[i] - Rm.byte[i]| over the four bytes, plus `acc`, mod 2^32.
pub fn result(rn: u32, rm: u32, acc: u32) u32 {
    var sum: u32 = acc;
    for (0..4) |k| {
        const shift: u5 = @intCast(k * 8);
        const a: u8 = @truncate(rn >> shift);
        const b: u8 = @truncate(rm >> shift);
        sum +%= if (a > b) a - b else b - a;
    }
    return sum;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const acc: u32 = if (f.ra == encodings.no_ra) 0 else cpu.regs.get(f.ra);
    cpu.regs.set(f.rd, result(cpu.regs.get(f.rn), cpu.regs.get(f.rm), acc));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_usad8 = @This();

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs the op with r1 = rn, r2 = rm, r3 = ra and returns r0.
fn run(hw2: u16, rn: u32, rm: u32, ra: u32) !u32 {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = rn;
    cpu.regs.low[2] = rm;
    cpu.regs.low[3] = ra;
    const t_exec = test_usad8.group.decode(wide(0xFB71, hw2)) orelse return error.NotClaimed;
    try t_exec(&cpu, wide(0xFB71, hw2));
    return cpu.regs.low[0];
}

test "usad8 r0, r1, r2 sums absolute byte differences" {
    // |0x10-0x20| + |0xFF-0x01| + |0x05-0x05| + |0x00-0x80| = 16 + 254 + 0 + 128
    try std.testing.expectEqual(@as(u32, 398), try run(0xF002, 0x0005_FF10, 0x8005_0120, 0));
}

test "usada8 r0, r1, r2, r3 adds the accumulator mod 2^32" {
    try std.testing.expectEqual(@as(u32, 0x0000_0003), try run(0x3002, 0x0000_0004, 0x0000_0000, 0xFFFF_FFFF));
}

test "op bits, sp/pc and ra = sp stay unclaimed" {
    try std.testing.expect(test_usad8.group.decode(wide(0xFB71, 0xF012)) == null); // hw2[7:4]
    try std.testing.expect(test_usad8.group.decode(wide(0xFB7D, 0xF002)) == null); // Rn = SP
    try std.testing.expect(test_usad8.group.decode(wide(0xFB71, 0xFF02)) == null); // Rd = PC
    try std.testing.expect(test_usad8.group.decode(wide(0xFB71, 0xF00F)) == null); // Rm = PC
    try std.testing.expect(test_usad8.group.decode(wide(0xFB71, 0xD002)) == null); // Ra = SP
    try std.testing.expect(test_usad8.group.decode(wide(0xFB61, 0xF002)) == null); // SMMLS row
}
