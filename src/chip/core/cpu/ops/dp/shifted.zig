//! 32-bit data processing with a shifted register (T2/T3 forms): AND, BIC,
//! ORR, ORN, EOR, ADD, ADC, SBC, SUB and RSB, Rd = Rn op shift(Rm), with the
//! aliases MOV/LSL/LSR/ASR/ROR/RRX and MVN (ORR and ORN with Rn of PC) and
//! TST, TEQ, CMN and CMP (AND, EOR, ADD and SUB with Rd of PC and S set).
//! The logical ops set N, Z and C from the shifter; the arithmetic ones set
//! NZCV. PKHBT/PKHTB is DSP and left for its own group.
//!
//! The UNPREDICTABLE register choices are left unclaimed, so the core stops
//! rather than guess. ADD and SUB with Rn of SP are allowed.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const flags = @import("../../flags.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const shift = @import("../../shift.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// Bits [15:9] of hw1.
    pub const mask: u16 = 0xFE00;
    pub const space: u16 = 0xEA00;
};

pub const opcodes = struct {
    pub const and_: u4 = 0b0000;
    pub const bic: u4 = 0b0001;
    pub const orr: u4 = 0b0010;
    pub const orn: u4 = 0b0011;
    pub const eor: u4 = 0b0100;
    pub const add: u4 = 0b1000;
    pub const adc: u4 = 0b1010;
    pub const sbc: u4 = 0b1011;
    pub const sub: u4 = 0b1101;
    pub const rsb: u4 = 0b1110;
};

pub const group: op.Group = .{ .name = "dp_shifted", .decode = decode };

pub const Fields = struct {
    opcode: u4,
    s: bool,
    rn: u4,
    rd: u4,
    rm: u4,
    kind: shift.Kind,
    imm5: u5,

    pub fn of(instr: Instr) ?Fields {
        if (instr.size != 4 or instr.hw1 & encodings.mask != encodings.space) return null;
        if (instr.hw2 & 0x8000 != 0) return null;
        const imm3: u5 = @intCast((instr.hw2 >> 12) & 0x7);
        const imm2: u5 = @intCast((instr.hw2 >> 6) & 0x3);
        return .{
            .opcode = @intCast((instr.hw1 >> 5) & 0xF),
            .s = instr.hw1 & 0x10 != 0,
            .rn = @intCast(instr.hw1 & 0xF),
            .rd = @intCast((instr.hw2 >> 8) & 0xF),
            .rm = @intCast(instr.hw2 & 0xF),
            .kind = @fromBackingInt(@intCast((instr.hw2 >> 4) & 0x3)),
            .imm5 = (imm3 << 2) | imm2,
        };
    }
};

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn logical(opcode: u4) bool {
    return opcode <= opcodes.eor;
}

fn known(opcode: u4) bool {
    return switch (opcode) {
        opcodes.and_, opcodes.bic, opcodes.orr, opcodes.orn, opcodes.eor => true,
        opcodes.add, opcodes.adc, opcodes.sbc, opcodes.sub, opcodes.rsb => true,
        else => false,
    };
}

/// Whether the register choices are architecturally defined for `f`.
pub fn allowed(f: Fields) bool {
    if (!known(f.opcode) or spOrPc(f.rm)) return false;
    const moves = f.opcode == opcodes.orr or f.opcode == opcodes.orn;
    if (moves and f.rn == 15) return !spOrPc(f.rd);
    const compares = switch (f.opcode) {
        opcodes.and_, opcodes.eor, opcodes.add, opcodes.sub => true,
        else => false,
    };
    if (compares and f.rd == 15 and f.s) return f.rn != 15;
    const add_sub = f.opcode == opcodes.add or f.opcode == opcodes.sub;
    if (add_sub and f.rn == 13) return f.rd != 15;
    return !spOrPc(f.rd) and !spOrPc(f.rn);
}

fn decode(instr: Instr) ?op.Exec {
    const f = Fields.of(instr) orelse return null;
    return if (allowed(f)) exec else null;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = Fields.of(instr).?;
    const carry = flags.carry(&cpu.regs);
    const m = shift.immShiftC(cpu.regs.get(f.rm), f.kind, f.imm5, carry);
    const n: u32 = if (f.rn == 15) 0 else cpu.regs.get(f.rn);
    if (logical(f.opcode)) {
        const result = switch (f.opcode) {
            opcodes.and_ => n & m.result,
            opcodes.bic => n & ~m.result,
            opcodes.orr => n | m.result,
            opcodes.orn => n | ~m.result,
            else => n ^ m.result,
        };
        if (f.rd != 15) cpu.regs.set(f.rd, result);
        if (f.s) flags.setNZC(&cpu.regs, result, m.carry);
        return;
    }
    const sum = switch (f.opcode) {
        opcodes.add => flags.addWithCarry(n, m.result, false),
        opcodes.adc => flags.addWithCarry(n, m.result, carry),
        opcodes.sbc => flags.addWithCarry(n, ~m.result, carry),
        opcodes.sub => flags.addWithCarry(n, ~m.result, true),
        else => flags.addWithCarry(~n, m.result, true),
    };
    if (f.rd == 13 and spExceedsLimit(cpu, f.opcode, m.result, sum.result)) return error.StackOverflow;
    if (f.rd != 15) cpu.regs.set(f.rd, sum.result);
    if (f.s) flags.setNZCV(&cpu.regs, sum);
}

fn spExceedsLimit(cpu: *const Cpu, opcode: u4, rhs: u32, result: u32) bool {
    if (opcode == opcodes.sub) return cpu.regs.spUnderflows(rhs);
    const limit = cpu.regs.spLimit();
    return limit != 0 and result < limit;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const test_flags = chip_root.core.cpu.flags;

const dp_shifted = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = dp_shifted.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
}

test "cmp.w r0, r1, lsr #24 is the blink_hal encoding and only sets flags" {
    var cpu = fresh();
    cpu.regs.low[0] = 0x0000_0001;
    cpu.regs.low[1] = 0x0100_0000;
    try run(&cpu, 0xEBB0, 0x6F11);
    try std.testing.expectEqual(@as(u32, 0x0000_0001), cpu.regs.low[0]);
    try std.testing.expect(cpu.regs.xpsr & test_flags.bits.z != 0);
    try std.testing.expect(cpu.regs.xpsr & test_flags.bits.c != 0);
}

test "add.w r2, r3, r4, lsr #4 adds the shifted register without flags" {
    var cpu = fresh();
    cpu.regs.low[3] = 10;
    cpu.regs.low[4] = 0x100;
    try run(&cpu, 0xEB03, 0x1214);
    try std.testing.expectEqual(@as(u32, 26), cpu.regs.low[2]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb, cpu.regs.xpsr);
}

test "ands.w takes C from the shifter" {
    var cpu = fresh();
    cpu.regs.low[1] = 0xFFFF_FFFF;
    cpu.regs.low[2] = 0x0000_0003;
    try run(&cpu, 0xEA11, 0x0052); // ands.w r0, r1, r2, lsr #1
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[0]);
    try std.testing.expect(cpu.regs.xpsr & test_flags.bits.c != 0);
}

test "mov.w with Rn of PC and mvn.w with Rn of PC" {
    var cpu = fresh();
    cpu.regs.low[5] = 0x0000_00F0;
    try run(&cpu, 0xEA4F, 0x1605); // mov.w r6, r5, lsl #4
    try std.testing.expectEqual(@as(u32, 0x0F00), cpu.regs.low[6]);
    try run(&cpu, 0xEA6F, 0x0705); // mvn.w r7, r5
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF0F), cpu.regs.low[7]);
}

test "rsb.w and sbc.w use the carry chain" {
    var cpu = fresh();
    cpu.regs.low[1] = 3;
    cpu.regs.low[2] = 10;
    try run(&cpu, 0xEBC1, 0x0002); // rsb.w r0, r1, r2
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.low[0]);
    try run(&cpu, 0xEB62, 0x0001); // sbc.w r0, r2, r1 with C clear
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.low[0]);
}

test "rrx through orr.w with Rn of PC" {
    var cpu = fresh();
    cpu.regs.xpsr |= test_flags.bits.c;
    cpu.regs.low[1] = 2;
    try run(&cpu, 0xEA5F, 0x0031); // movs.w r0, r1, rrx
    try std.testing.expectEqual(@as(u32, 0x8000_0001), cpu.regs.low[0]);
    try std.testing.expect(cpu.regs.xpsr & test_flags.bits.c == 0);
}

test "add.w with Rn of SP is claimed, SP or PC elsewhere is not" {
    try std.testing.expect(dp_shifted.group.decode(wide(0xEB0D, 0x0001)) != null);
    try std.testing.expect(dp_shifted.group.decode(wide(0xEA01, 0x0D02)) == null);
    try std.testing.expect(dp_shifted.group.decode(wide(0xEA01, 0x000F)) == null);
    try std.testing.expect(dp_shifted.group.decode(wide(0xEAC1, 0x0002)) == null); // PKH
    try std.testing.expect(dp_shifted.group.decode(wide(0xEB01, 0x8002)) == null);
}

test "sub.w and negative add.w writing SP fault StackOverflow across MSPLIM" {
    var cpu = fresh();
    cpu.regs.msp = 0x2000_0200;
    cpu.regs.msplim = 0x2000_0100;
    cpu.regs.set(2, 0x180);
    // sub.w sp, sp, r2 -> hw1 0xEBAD, hw2 0x0D02
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0xEBAD, 0x0D02));
    try std.testing.expectEqual(@as(u32, 0x2000_0200), cpu.regs.msp);
    // add.w sp, sp, r2 with negative r2 = -0x180 -> hw1 0xEB0D, hw2 0x0D02
    cpu.regs.set(2, 0xFFFF_FE80);
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0xEB0D, 0x0D02));
    try std.testing.expectEqual(@as(u32, 0x2000_0200), cpu.regs.msp);
}
