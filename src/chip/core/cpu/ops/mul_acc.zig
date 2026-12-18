//! The 32-bit multiplies with an optional accumulate (T2 and T1): MUL, MLA and
//! MLS. Rd = Rn * Rm, plus Ra for MLA and subtracted from Ra for MLS; only
//! the low 32 bits are kept. None of them touch the flags. MUL is MLA with
//! the Ra field set to PC.
//!
//! SP or PC in Rd, Rn or Rm is UNPREDICTABLE, as are Ra of SP and an MLS with
//! Ra of PC; all are left unclaimed.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFFF0;
    pub const mla_mls: u16 = 0xFB00;
    /// hw2[7:4] picks MLA (0000) or MLS (0001).
    pub const hw2_op2: u16 = 0x00F0;
    pub const op2_mla: u16 = 0x0000;
    pub const op2_mls: u16 = 0x0010;
};

pub const group: op.Group = .{ .name = "mul_acc", .decode = decode };

pub const Kind = enum { mul, mla, mls };

pub const Fields = struct {
    kind: Kind,
    rn: u4,
    rm: u4,
    rd: u4,
    ra: u4,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.mla_mls) return null;
        const ra: u4 = @intCast(instr.hw2 >> 12);
        const kind: Kind = switch (instr.hw2 & encodings.hw2_op2) {
            encodings.op2_mla => if (ra == 15) .mul else .mla,
            encodings.op2_mls => .mls,
            else => return null,
        };
        return .{
            .kind = kind,
            .rn = @intCast(instr.hw1 & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .ra = ra,
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (spOrPc(f.rd) or spOrPc(f.rn) or spOrPc(f.rm)) return null;
    if (f.kind != .mul and spOrPc(f.ra)) return null;
    return exec;
}

/// What Rd gets from the current Rn, Rm and Ra.
pub fn result(kind: Kind, rn: u32, rm: u32, ra: u32) u32 {
    const product = rn *% rm;
    return switch (kind) {
        .mul => product,
        .mla => ra +% product,
        .mls => ra -% product,
    };
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const ra = if (f.kind == .mul) 0 else cpu.regs.get(f.ra);
    cpu.regs.set(f.rd, result(f.kind, cpu.regs.get(f.rn), cpu.regs.get(f.rm), ra));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const mul_acc = @This();

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const t_exec = mul_acc.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try t_exec(cpu, wide(hw1, hw2));
}

test "mul r0, r1, r2 keeps the low 32 bits and leaves the flags" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0x1_0001;
    cpu.regs.low[2] = 0x1_0003;
    const xpsr = cpu.regs.xpsr;
    try run(&cpu, 0xFB01, 0xF002);
    try std.testing.expectEqual(@as(u32, 0x0004_0003), cpu.regs.low[0]);
    try std.testing.expectEqual(xpsr, cpu.regs.xpsr);
}

test "mla r0, r1, r2, r3 adds Ra" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 6;
    cpu.regs.low[2] = 7;
    cpu.regs.low[3] = 100;
    try run(&cpu, 0xFB01, 0x3002);
    try std.testing.expectEqual(@as(u32, 142), cpu.regs.low[0]);
}

test "mls r0, r1, r2, r3 subtracts from Ra and wraps" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 6;
    cpu.regs.low[2] = 7;
    cpu.regs.low[3] = 40;
    try run(&cpu, 0xFB01, 0x3012);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFE), cpu.regs.low[0]);
}

test "unpredictable registers and other op2 values stay unclaimed" {
    try std.testing.expect(mul_acc.group.decode(wide(0xFB0D, 0xF002)) == null); // Rn = SP
    try std.testing.expect(mul_acc.group.decode(wide(0xFB01, 0xFF02)) == null); // Rd = PC
    try std.testing.expect(mul_acc.group.decode(wide(0xFB01, 0xF00F)) == null); // Rm = PC
    try std.testing.expect(mul_acc.group.decode(wide(0xFB01, 0xD002)) == null); // Ra = SP
    try std.testing.expect(mul_acc.group.decode(wide(0xFB01, 0xF012)) == null); // MLS Ra = PC
    try std.testing.expect(mul_acc.group.decode(wide(0xFB01, 0x3022)) == null); // op2 0010
    try std.testing.expect(mul_acc.group.decode(wide(0xFB11, 0x3002)) == null); // SMLA<x><y>
}
