//! The arithmetic 32-bit data processing (modified immediate) forms: ADD,
//! ADC, SBC, SUB and RSB, with CMN and CMP (ADD and SUB with Rd of PC and S
//! set) and the SP forms of ADD and SUB. With S set they write NZCV.
//!
//! The UNPREDICTABLE register choices and immediates are left unclaimed, so
//! the core stops rather than guess.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Fields = @import("fields.zig").Fields;
const flags = @import("../../flags.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const thumb_imm = @import("../../thumb_imm.zig");

const chip_root = @import("../../../../root.zig");

pub const opcodes = struct {
    pub const add: u4 = 0b1000;
    pub const adc: u4 = 0b1010;
    pub const sbc: u4 = 0b1011;
    pub const sub: u4 = 0b1101;
    pub const rsb: u4 = 0b1110;
};

pub const group: op.Group = .{ .name = "imm_arith", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    switch (f.opcode) {
        opcodes.add, opcodes.adc, opcodes.sbc, opcodes.sub, opcodes.rsb => {},
        else => return null,
    }
    if (!thumb_imm.valid(instr)) return null;
    return if (allowed(f)) exec else null;
}

fn allowed(f: Fields) bool {
    const add_sub = f.opcode == opcodes.add or f.opcode == opcodes.sub;
    if (add_sub and f.rd == 15 and f.s) return f.rn != 15;
    if (add_sub and f.rn == 13) return f.rd != 15;
    return !f.rdIsSpOrPc() and !f.rnIsSpOrPc();
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const imm = thumb_imm.expandC(thumb_imm.imm12(instr), false).?.result;
    const n = cpu.regs.get(f.rn);
    const carry = flags.carry(&cpu.regs);
    const sum = switch (f.opcode) {
        opcodes.add => flags.addWithCarry(n, imm, false),
        opcodes.adc => flags.addWithCarry(n, imm, carry),
        opcodes.sbc => flags.addWithCarry(n, ~imm, carry),
        opcodes.sub => flags.addWithCarry(n, ~imm, true),
        else => flags.addWithCarry(~n, imm, true),
    };
    if (f.rd == 13 and f.opcode == opcodes.sub and cpu.regs.spUnderflows(imm)) return error.StackOverflow;
    if (f.rd != 15) cpu.regs.set(f.rd, sum.result);
    if (f.s) flags.setNZCV(&cpu.regs, sum);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const bits = chip_root.core.cpu.flags.bits;

const imm_arith = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = imm_arith.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

fn fresh(nzcv: u32) test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb | nzcv } };
    cpu.regs.msp = 0x2000_1000;
    return cpu;
}

test "add.w r1, r2, #0x100" {
    var cpu = fresh(0);
    cpu.regs.set(2, 5);
    try run(&cpu, 0xF502, 0x7180);
    try std.testing.expectEqual(@as(u32, 0x105), cpu.regs.get(1));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & 0xF000_0000);
}

test "cmp.w r0, #1 on equal values sets Z and C" {
    var cpu = fresh(bits.n);
    cpu.regs.set(0, 1);
    try run(&cpu, 0xF1B0, 0x0F01);
    try std.testing.expectEqual(bits.z | bits.c, cpu.regs.xpsr & 0xF000_0000);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.get(0));
}

test "adds.w overflows into V" {
    var cpu = fresh(0);
    cpu.regs.set(4, 0x7FFF_FFFF);
    try run(&cpu, 0xF114, 0x0401);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), cpu.regs.get(4));
    try std.testing.expectEqual(bits.n | bits.v, cpu.regs.xpsr & 0xF000_0000);
}

test "adc and sbc use the carry" {
    var cpu = fresh(bits.c);
    cpu.regs.set(1, 10);
    try run(&cpu, 0xF141, 0x0001);
    try std.testing.expectEqual(@as(u32, 12), cpu.regs.get(0));
    try run(&cpu, 0xF161, 0x0001);
    try std.testing.expectEqual(@as(u32, 9), cpu.regs.get(0));
}

test "rsb r0, r1, #0 negates" {
    var cpu = fresh(0);
    cpu.regs.set(1, 5);
    try run(&cpu, 0xF1C1, 0x0000);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFB), cpu.regs.get(0));
}

test "sub.w sp, sp, #8 moves the stack pointer" {
    var cpu = fresh(0);
    try run(&cpu, 0xF1AD, 0x0D08);
    try std.testing.expectEqual(@as(u32, 0x2000_0FF8), cpu.regs.get(13));
}

test "unpredictable forms and other opcodes are left unclaimed" {
    try std.testing.expect(imm_arith.group.decode(wide(0xF10F, 0x0001)) == null);
    try std.testing.expect(imm_arith.group.decode(wide(0xF1BF, 0x0F01)) == null);
    try std.testing.expect(imm_arith.group.decode(wide(0xF141, 0x0D01)) == null);
    try std.testing.expect(imm_arith.group.decode(wide(0xF1AD, 0x0F08)) == null);
    try std.testing.expect(imm_arith.group.decode(wide(0xF04F, 0x0001)) == null);
}

test "sub.w sp, sp, #const faults StackOverflow when crossing MSPLIM" {
    var cpu = fresh(0);
    cpu.regs.msp = 0x2000_1000;
    cpu.regs.msplim = 0x2000_0800;
    // sub.w sp, sp, #0x1000 -> imm12 = 0xA00 (rot=20, 0x80>>20 = 0x1000): hw1 0xF5AD, hw2 0x5D80
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0xF5AD, 0x5D80));
    try std.testing.expectEqual(@as(u32, 0x2000_1000), cpu.regs.msp);
}
