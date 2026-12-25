//! ADDW and SUBW with a plain 12-bit immediate (ADD T4, SUB T4), plus their
//! Rn = PC forms, ADR T3 and T2. imm12 is i:imm3:imm8, never rotated, and
//! none of them touch the flags. ADR adds to the word-aligned PC.
//!
//! Rd of PC is UNPREDICTABLE, and Rd of SP is only legal when Rn is SP;
//! both are left unclaimed.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const encodings = struct {
    /// hw1 with i ([10]) and Rn ([3:0]) masked out.
    pub const mask: u16 = 0xFBF0;
    pub const addw: u16 = 0xF200;
    pub const subw: u16 = 0xF2A0;
    /// hw2[15] is zero in both.
    pub const hw2_zero: u16 = 0x8000;
};

pub const group: op.Group = .{ .name = "add_sub_wide", .decode = decode };

pub const Fields = struct {
    sub: bool,
    rn: u4,
    rd: u4,
    imm12: u32,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw2 & encodings.hw2_zero != 0) return null;
        const sub = switch (instr.hw1 & encodings.mask) {
            encodings.addw => false,
            encodings.subw => true,
            else => return null,
        };
        const i: u32 = (instr.hw1 >> 10) & 0x1;
        const imm3: u32 = (instr.hw2 >> 12) & 0x7;
        return .{
            .sub = sub,
            .rn = @intCast(instr.hw1 & 0xF),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .imm12 = (i << 11) | (imm3 << 8) | (instr.hw2 & 0xFF),
        };
    }
};

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (f.rd == 15) return null;
    if (f.rd == 13 and f.rn != 13) return null;
    return exec;
}

/// The base value: Align(PC, 4) for ADR, Rn otherwise.
fn base(cpu: *Cpu, instr: Instr, rn: u4) u32 {
    if (rn == 15) return (instr.address +% 4) & ~@as(u32, 3);
    return cpu.regs.get(rn);
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    if (f.rd == 13 and f.sub and cpu.regs.spUnderflows(f.imm12)) return error.StackOverflow;
    const b = base(cpu, instr, f.rn);
    cpu.regs.set(f.rd, if (f.sub) b -% f.imm12 else b +% f.imm12);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const add_sub_wide = @This();

fn wide(address: u32, hw1: u16, hw2: u16) test_Instr {
    return .{ .address = address, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, instr: test_Instr) !void {
    const t_exec = add_sub_wide.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
}

test "addw r3, r3, #575 is the threadx_blink encoding and keeps the flags" {
    var cpu = fresh();
    cpu.regs.low[3] = 0x1000;
    try run(&cpu, wide(0, 0xF203, 0x233F));
    try std.testing.expectEqual(@as(u32, 0x1000 + 0x23F), cpu.regs.low[3]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb, cpu.regs.xpsr);
}

test "subw takes i into bit 11 and wraps" {
    var cpu = fresh();
    cpu.regs.low[1] = 0x10;
    try run(&cpu, wide(0, 0xF6A1, 0x0000)); // subw r0, r1, #0x800
    try std.testing.expectEqual(@as(u32, 0x10) -% 0x800, cpu.regs.low[0]);
}

test "adr adds to and subtracts from the word-aligned PC" {
    var cpu = fresh();
    try run(&cpu, wide(0x0200_1002, 0xF20F, 0x0210)); // adr.w r2, #+0x10
    try std.testing.expectEqual(@as(u32, 0x0200_1004 + 0x10), cpu.regs.low[2]);
    try run(&cpu, wide(0x0200_1002, 0xF2AF, 0x0210)); // adr.w r2, #-0x10
    try std.testing.expectEqual(@as(u32, 0x0200_1004 - 0x10), cpu.regs.low[2]);
}

test "addw sp, sp is claimed; rd of sp from another rn and rd of pc are not" {
    var cpu = fresh();
    cpu.regs.msp = 0x2000_0100;
    try run(&cpu, wide(0, 0xF20D, 0x0D08)); // addw sp, sp, #8
    try std.testing.expectEqual(@as(u32, 0x2000_0108), cpu.regs.sp());
    try std.testing.expect(add_sub_wide.group.decode(wide(0, 0xF203, 0x0D08)) == null);
    try std.testing.expect(add_sub_wide.group.decode(wide(0, 0xF203, 0x0F08)) == null);
}

test "movw, movt and hw2 bit 15 stay out" {
    try std.testing.expect(add_sub_wide.group.decode(wide(0, 0xF240, 0x0000)) == null);
    try std.testing.expect(add_sub_wide.group.decode(wide(0, 0xF2C0, 0x0000)) == null);
    try std.testing.expect(add_sub_wide.group.decode(wide(0, 0xF203, 0x833F)) == null);
}

test "subw sp, sp, #imm12 faults StackOverflow when crossing MSPLIM" {
    var cpu = fresh();
    cpu.regs.msp = 0x2000_0200;
    cpu.regs.msplim = 0x2000_0100;
    // subw sp, sp, #0x200 -> hw1 0xF2AD (i=0, rn=13), hw2 0x2D00 (imm3=2, rd=13, imm8=0)
    try std.testing.expectError(error.StackOverflow, run(&cpu, wide(0, 0xF2AD, 0x2D00)));
    try std.testing.expectEqual(@as(u32, 0x2000_0200), cpu.regs.msp);
}
