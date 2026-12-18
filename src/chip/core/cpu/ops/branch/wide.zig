//! The 32-bit branches: B<cond>.W (T3), B.W (T4) and BL (T1). Each branches
//! relative to its own address plus 4. BL also leaves that return address,
//! with bit 0 set for Thumb, in LR.
//!
//! T3 conditions 0b111x encode the miscellaneous control space (MSR, MRS,
//! hints, barriers), which is not a branch and is left to its own group.
const std = @import("std");

const cond = @import("../../cond.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xF800;
    pub const hw1: u16 = 0xF000;
    /// hw2 bits [15:14] and [12] pick the form.
    pub const hw2_mask: u16 = 0xD000;
    pub const b_cond: u16 = 0x8000;
    pub const b: u16 = 0x9000;
    pub const bl: u16 = 0xD000;
};

pub const group: op.Group = .{ .name = "branch_wide", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    return switch (instr.hw2 & encodings.hw2_mask) {
        encodings.bl => bl,
        encodings.b => always,
        encodings.b_cond => if ((instr.hw1 >> 7) & 0x7 == 0x7) null else conditional,
        else => null,
    };
}

fn bit(value: u16, n: u4) u32 {
    return (value >> n) & 1;
}

/// T4 and BL: S:I1:I2:imm10:imm11:'0', where In is NOT(Jn XOR S).
pub fn offset24(instr: Instr) i32 {
    const s = bit(instr.hw1, 10);
    const in1 = ~(bit(instr.hw2, 13) ^ s) & 1;
    const in2 = ~(bit(instr.hw2, 11) ^ s) & 1;
    const imm10: u32 = instr.hw1 & 0x3FF;
    const imm11: u32 = instr.hw2 & 0x7FF;
    const raw: u25 = @intCast((s << 24) | (in1 << 23) | (in2 << 22) | (imm10 << 12) | (imm11 << 1));
    return @as(i25, @bitCast(raw));
}

/// T3: S:J2:J1:imm6:imm11:'0'.
pub fn offset20(instr: Instr) i32 {
    const s = bit(instr.hw1, 10);
    const j1 = bit(instr.hw2, 13);
    const j2 = bit(instr.hw2, 11);
    const imm6: u32 = instr.hw1 & 0x3F;
    const imm11: u32 = instr.hw2 & 0x7FF;
    const raw: u21 = @intCast((s << 20) | (j2 << 19) | (j1 << 18) | (imm6 << 12) | (imm11 << 1));
    return @as(i21, @bitCast(raw));
}

fn target(address: u32, offset: i32) u32 {
    return address +% 4 +% @as(u32, @bitCast(offset));
}

fn bl(cpu: *Cpu, instr: Instr) op.Error!void {
    cpu.regs.lr = (instr.address +% 4) | 1;
    cpu.regs.pc = target(instr.address, offset24(instr));
}

fn always(cpu: *Cpu, instr: Instr) op.Error!void {
    cpu.regs.pc = target(instr.address, offset24(instr));
}

fn conditional(cpu: *Cpu, instr: Instr) op.Error!void {
    const c: u4 = @intCast((instr.hw1 >> 6) & 0xF);
    if (!cond.passed(c, cpu.regs.xpsr)) return;
    cpu.regs.pc = target(instr.address, offset20(instr));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const bits = chip_root.core.cpu.flags.bits;

const branch_wide = @This();

fn at(address: u32, hw1: u16, hw2: u16) test_Instr {
    return .{ .address = address, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, instr: test_Instr) !void {
    const exec = branch_wide.group.decode(instr) orelse return error.NotClaimed;
    cpu.regs.pc = instr.address +% 4;
    try exec(cpu, instr);
}

fn fresh(nzcv: u32) test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb | nzcv } };
}

test "bl forward sets lr to the return address with the thumb bit" {
    var cpu = fresh(0);
    try run(&cpu, at(0x0200_2F82, 0xF000, 0xF933));
    try std.testing.expectEqual(@as(u32, 0x0200_2F86 + 0x266), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x0200_2F87), cpu.regs.lr);
}

test "bl backward sign-extends through S, I1 and I2" {
    // bl .-0x1000 at 0x2000: S=1, J1=J2=1 (I1=I2=1), imm10=0x3FF, imm11=0x7FE.
    var cpu = fresh(0);
    try run(&cpu, at(0x2000, 0xF7FF, 0xFFFE));
    try std.testing.expectEqual(@as(i32, -4), branch_wide.offset24(at(0, 0xF7FF, 0xFFFE)));
    try std.testing.expectEqual(@as(u32, 0x2000), cpu.regs.pc);
    try std.testing.expectEqual(@as(i32, 0x00FF_FFFE), branch_wide.offset24(at(0, 0xF3FF, 0xD7FF)));
    try std.testing.expectEqual(@as(i32, -0x0100_0000), branch_wide.offset24(at(0, 0xF400, 0xD000)));
}

test "b.w jumps without touching lr" {
    var cpu = fresh(0);
    cpu.regs.lr = 0x1234;
    try run(&cpu, at(0x1000, 0xF000, 0xB800));
    try std.testing.expectEqual(@as(u32, 0x1004), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.regs.lr);
}

test "beq.w follows Z" {
    // beq.w .+0x104: cond 0000, imm6 0, imm11 0x80.
    var taken = fresh(bits.z);
    try run(&taken, at(0x1000, 0xF000, 0x8080));
    try std.testing.expectEqual(@as(u32, 0x1104), taken.regs.pc);
    var not_taken = fresh(0);
    try run(&not_taken, at(0x1000, 0xF000, 0x8080));
    try std.testing.expectEqual(@as(u32, 0x1004), not_taken.regs.pc);
    try std.testing.expectEqual(@as(i32, -2), branch_wide.offset20(at(0, 0xF43F, 0xAFFF)));
}

test "the miscellaneous control space and non-branches are not claimed" {
    try std.testing.expect(branch_wide.group.decode(at(0, 0xF3BF, 0x8F4F)) == null);
    try std.testing.expect(branch_wide.group.decode(at(0, 0xF3EF, 0x8008)) == null);
    try std.testing.expect(branch_wide.group.decode(at(0, 0xF44F, 0x4225)) == null);
    try std.testing.expect(branch_wide.group.decode(at(0, 0xF000, 0xC000)) == null);
}
