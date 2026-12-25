//! The 16-bit data-processing register block (0x4000-0x43FF): AND, EOR,
//! LSL/LSR/ASR/ROR by register, ADC, SBC, TST, RSB #0, CMP, CMN, ORR, MUL,
//! BIC and MVN, all T1 with Rdn in [2:0] and Rm in [5:3]. TST, CMP and CMN
//! always set the flags; the rest set them only outside an IT block.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const flags = @import("../../flags.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const shift = @import("../../shift.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xFC00;
    pub const block: u16 = 0x4000;
};

/// Bits [9:6], in Arm ARM order.
pub const Opcode = enum(u4) {
    and_ = 0x0,
    eor = 0x1,
    lsl = 0x2,
    lsr = 0x3,
    asr = 0x4,
    adc = 0x5,
    sbc = 0x6,
    ror = 0x7,
    tst = 0x8,
    rsb = 0x9,
    cmp = 0xA,
    cmn = 0xB,
    orr = 0xC,
    mul = 0xD,
    bic = 0xE,
    mvn = 0xF,
};

pub const group: op.Group = .{ .name = "dp_reg", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.block) return null;
    return exec;
}

/// What an opcode leaves behind: the value, whether it is written back, and
/// which flags it produces.
const Outcome = struct {
    result: u32,
    write: bool = true,
    always_flags: bool = false,
    kind: enum { nz, nzc, nzcv } = .nz,
    carry: bool = false,
    overflow: bool = false,
};

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const opcode: Opcode = @fromBackingInt(@intCast((instr.hw1 >> 6) & 0xF));
    const rdn: u4 = @intCast(instr.hw1 & 0x7);
    const rm: u4 = @intCast((instr.hw1 >> 3) & 0x7);
    const out = compute(opcode, cpu.regs.get(rdn), cpu.regs.get(rm), flags.carry(&cpu.regs));
    if (out.write) cpu.regs.set(rdn, out.result);
    if (!out.always_flags and flags.inItBlock(&cpu.regs)) return;
    switch (out.kind) {
        .nz => flags.setNZ(&cpu.regs, out.result),
        .nzc => flags.setNZC(&cpu.regs, out.result, out.carry),
        .nzcv => flags.setNZCV(&cpu.regs, .{ .result = out.result, .carry = out.carry, .overflow = out.overflow }),
    }
}

fn arith(sum: flags.Sum, write: bool) Outcome {
    return .{
        .result = sum.result,
        .write = write,
        .always_flags = !write,
        .kind = .nzcv,
        .carry = sum.carry,
        .overflow = sum.overflow,
    };
}

fn shifted(value: u32, kind: shift.Kind, rm: u32, carry_in: bool) Outcome {
    const out = shift.shiftC(value, kind, rm & 0xFF, carry_in);
    return .{ .result = out.result, .kind = .nzc, .carry = out.carry };
}

/// x is Rdn, y is Rm. Logical ops and MUL leave C (and V) alone, which the
/// .nz kind does by not touching them.
pub fn compute(opcode: Opcode, x: u32, y: u32, carry_in: bool) Outcome {
    return switch (opcode) {
        .and_ => .{ .result = x & y },
        .eor => .{ .result = x ^ y },
        .orr => .{ .result = x | y },
        .bic => .{ .result = x & ~y },
        .mvn => .{ .result = ~y },
        .mul => .{ .result = x *% y },
        .tst => .{ .result = x & y, .write = false, .always_flags = true },
        .lsl => shifted(x, .lsl, y, carry_in),
        .lsr => shifted(x, .lsr, y, carry_in),
        .asr => shifted(x, .asr, y, carry_in),
        .ror => shifted(x, .ror, y, carry_in),
        .adc => arith(flags.addWithCarry(x, y, carry_in), true),
        .sbc => arith(flags.addWithCarry(x, ~y, carry_in), true),
        // RSB Rd, Rn, #0: Rd is [2:0], Rn is [5:3], so the operand is y.
        .rsb => arith(flags.addWithCarry(~y, 0, true), true),
        .cmp => arith(flags.addWithCarry(x, ~y, true), false),
        .cmn => arith(flags.addWithCarry(x, y, false), false),
    };
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_regs = chip_root.core.cpu.regs;

const test_flags = chip_root.core.cpu.flags;

const dp_reg = @This();

const thumb = test_regs.xpsr_bits.thumb;

const N = test_flags.bits.n;

const Z = test_flags.bits.z;

const C = test_flags.bits.c;

const V = test_flags.bits.v;

/// hw1 0x4000 | opcode << 6 | rm << 3 | rdn, with r0 = x and r1 = y.
const Case = struct { opcode: u4, x: u32, y: u32, carry_in: bool = false, r0: u32, apsr: u32 };

const cases = [_]Case{
    .{ .opcode = 0x0, .x = 0xF0F0, .y = 0x0FF0, .r0 = 0x00F0, .apsr = 0 },
    .{ .opcode = 0x0, .x = 0xF0, .y = 0x0F, .carry_in = true, .r0 = 0, .apsr = Z | C },
    .{ .opcode = 0x1, .x = 0x8000_0000, .y = 1, .r0 = 0x8000_0001, .apsr = N },
    .{ .opcode = 0x2, .x = 0x8000_0001, .y = 1, .r0 = 2, .apsr = C },
    .{ .opcode = 0x2, .x = 1, .y = 0x100, .carry_in = true, .r0 = 1, .apsr = C }, // amount = Rm[7:0] = 0
    .{ .opcode = 0x3, .x = 0x8000_0000, .y = 32, .r0 = 0, .apsr = Z | C },
    .{ .opcode = 0x4, .x = 0x8000_0000, .y = 33, .r0 = 0xFFFF_FFFF, .apsr = N | C },
    .{ .opcode = 0x5, .x = 1, .y = 2, .carry_in = true, .r0 = 4, .apsr = 0 },
    .{ .opcode = 0x6, .x = 5, .y = 5, .carry_in = false, .r0 = 0xFFFF_FFFF, .apsr = N },
    .{ .opcode = 0x6, .x = 5, .y = 5, .carry_in = true, .r0 = 0, .apsr = Z | C },
    .{ .opcode = 0x7, .x = 0x1, .y = 1, .r0 = 0x8000_0000, .apsr = N | C },
    .{ .opcode = 0x7, .x = 0x8000_0000, .y = 32, .r0 = 0x8000_0000, .apsr = N | C },
    .{ .opcode = 0x8, .x = 0xF0, .y = 0x0F, .r0 = 0xF0, .apsr = Z },
    .{ .opcode = 0x9, .x = 0x99, .y = 1, .r0 = 0xFFFF_FFFF, .apsr = N },
    .{ .opcode = 0x9, .x = 0x99, .y = 0, .r0 = 0, .apsr = Z | C },
    .{ .opcode = 0x9, .x = 0x99, .y = 0x8000_0000, .r0 = 0x8000_0000, .apsr = N | V },
    .{ .opcode = 0xA, .x = 3, .y = 3, .r0 = 3, .apsr = Z | C },
    .{ .opcode = 0xA, .x = 0x8000_0000, .y = 1, .r0 = 0x8000_0000, .apsr = C | V },
    .{ .opcode = 0xB, .x = 0xFFFF_FFFF, .y = 1, .r0 = 0xFFFF_FFFF, .apsr = Z | C },
    .{ .opcode = 0xC, .x = 0x0F, .y = 0xF0, .r0 = 0xFF, .apsr = 0 },
    .{ .opcode = 0xD, .x = 0x1_0000, .y = 0x1_0000, .carry_in = true, .r0 = 0, .apsr = Z | C },
    .{ .opcode = 0xE, .x = 0xFF, .y = 0x0F, .r0 = 0xF0, .apsr = 0 },
    .{ .opcode = 0xF, .x = 0x99, .y = 0, .r0 = 0xFFFF_FFFF, .apsr = N },
};

fn run(cpu: *test_Cpu, hw1: u16) !void {
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = hw1, .size = 2 };
    const t_exec = dp_reg.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

test "every opcode matches the pseudocode outside an IT block" {
    for (cases) |case| {
        var cpu: test_Cpu = .{ .bus = undefined, .regs = .{ .xpsr = thumb | (if (case.carry_in) C else 0) } };
        cpu.regs.low[0] = case.x;
        cpu.regs.low[1] = case.y;
        try run(&cpu, 0x4000 | (@as(u16, case.opcode) << 6) | (1 << 3));
        try std.testing.expectEqual(case.r0, cpu.regs.low[0]);
        try std.testing.expectEqual(case.y, cpu.regs.low[1]);
        try std.testing.expectEqual(thumb | case.apsr, cpu.regs.xpsr);
    }
}

test "cmp r3, r1 (0x428b) compares the right registers" {
    var cpu: test_Cpu = .{ .bus = undefined, .regs = .{ .xpsr = thumb } };
    cpu.regs.low[3] = 1;
    cpu.regs.low[1] = 2;
    try run(&cpu, 0x428B);
    try std.testing.expectEqual(thumb | N, cpu.regs.xpsr);
}

test "inside an IT block only TST, CMP and CMN set flags" {
    const it: u32 = 1 << 11;
    for (cases) |case| {
        var cpu: test_Cpu = .{ .bus = undefined, .regs = .{ .xpsr = thumb | it } };
        cpu.regs.low[0] = case.x;
        cpu.regs.low[1] = case.y;
        try run(&cpu, 0x4000 | (@as(u16, case.opcode) << 6) | (1 << 3));
        const always = case.opcode == 0x8 or case.opcode == 0xA or case.opcode == 0xB;
        if (!always) try std.testing.expectEqual(thumb | it, cpu.regs.xpsr);
    }
}

test "outside the block is not claimed" {
    for ([_]u16{ 0x3FFF, 0x4400, 0x4700, 0x4800 }) |hw1| {
        try std.testing.expect(dp_reg.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}
