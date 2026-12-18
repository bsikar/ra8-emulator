//! The logical 32-bit data processing (modified immediate) forms: AND, BIC,
//! ORR, ORN, EOR, with MOV and MVN (ORR and ORN with Rn of PC) and TST and
//! TEQ (AND and EOR with Rd of PC and S set). With S set they write N and Z,
//! and C from the immediate's expansion; V is left alone.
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
    pub const and_: u4 = 0b0000;
    pub const bic: u4 = 0b0001;
    pub const orr: u4 = 0b0010;
    pub const orn: u4 = 0b0011;
    pub const eor: u4 = 0b0100;
};

pub const group: op.Group = .{ .name = "imm_logic", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    if (f.opcode > opcodes.eor or !thumb_imm.valid(instr)) return null;
    return if (allowed(f)) exec else null;
}

fn allowed(f: Fields) bool {
    const moves = f.opcode == opcodes.orr or f.opcode == opcodes.orn;
    if (moves and f.rn == 15) return !f.rdIsSpOrPc();
    const tests = f.opcode == opcodes.and_ or f.opcode == opcodes.eor;
    if (tests and f.rd == 15 and f.s) return !f.rnIsSpOrPc();
    return !f.rdIsSpOrPc() and !f.rnIsSpOrPc();
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const imm = thumb_imm.expandC(thumb_imm.imm12(instr), flags.carry(&cpu.regs)).?;
    const n: u32 = if (f.rn == 15) 0 else cpu.regs.get(f.rn);
    const result = switch (f.opcode) {
        opcodes.and_ => n & imm.result,
        opcodes.bic => n & ~imm.result,
        opcodes.orr => n | imm.result,
        opcodes.orn => n | ~imm.result,
        else => n ^ imm.result,
    };
    if (f.rd != 15) cpu.regs.set(f.rd, result);
    if (f.s) flags.setNZC(&cpu.regs, result, imm.carry);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const bits = chip_root.core.cpu.flags.bits;

const imm_logic = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = imm_logic.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

fn fresh(nzcv: u32) test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb | nzcv } };
}

test "mov.w r2, #0xa500 writes Rd and leaves the flags" {
    var cpu = fresh(bits.c | bits.z);
    try run(&cpu, 0xF44F, 0x4225);
    try std.testing.expectEqual(@as(u32, 0xA500), cpu.regs.get(2));
    try std.testing.expectEqual(bits.c | bits.z, cpu.regs.xpsr & 0xF000_0000);
}

test "movs.w r3, #0x80000000 sets N and the rotation's carry" {
    var cpu = fresh(bits.z | bits.v);
    try run(&cpu, 0xF05F, 0x4300);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), cpu.regs.get(3));
    try std.testing.expectEqual(bits.n | bits.c | bits.v, cpu.regs.xpsr & 0xF000_0000);
}

test "mvn r0, #0x01010101" {
    var cpu = fresh(0);
    try run(&cpu, 0xF06F, 0x3001);
    try std.testing.expectEqual(@as(u32, 0xFEFE_FEFE), cpu.regs.get(0));
}

test "and, bic, orr, orn and eor against r1" {
    var cpu = fresh(0);
    cpu.regs.set(1, 0x0000_0FF0);
    try run(&cpu, 0xF001, 0x00FF);
    try std.testing.expectEqual(@as(u32, 0xF0), cpu.regs.get(0));
    try run(&cpu, 0xF021, 0x00FF);
    try std.testing.expectEqual(@as(u32, 0xF00), cpu.regs.get(0));
    try run(&cpu, 0xF041, 0x000F);
    try std.testing.expectEqual(@as(u32, 0xFFF), cpu.regs.get(0));
    try run(&cpu, 0xF061, 0x00FF);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF0), cpu.regs.get(0));
    try run(&cpu, 0xF081, 0x00FF);
    try std.testing.expectEqual(@as(u32, 0xF0F), cpu.regs.get(0));
}

test "tst r1, #0xff only sets the flags" {
    var cpu = fresh(0);
    cpu.regs.set(1, 0x100);
    try run(&cpu, 0xF011, 0x0FFF);
    try std.testing.expectEqual(bits.z, cpu.regs.xpsr & 0xF000_0000);
    try std.testing.expectEqual(@as(u32, 0x100), cpu.regs.get(1));
}

test "unpredictable forms are left unclaimed" {
    try std.testing.expect(imm_logic.group.decode(wide(0xF04F, 0x0D00)) == null);
    try std.testing.expect(imm_logic.group.decode(wide(0xF04F, 0x1000)) == null);
    try std.testing.expect(imm_logic.group.decode(wide(0xF001, 0x0F01)) == null);
    try std.testing.expect(imm_logic.group.decode(wide(0xF00D, 0x0001)) == null);
    try std.testing.expect(imm_logic.group.decode(wide(0xF101, 0x0001)) == null);
}
