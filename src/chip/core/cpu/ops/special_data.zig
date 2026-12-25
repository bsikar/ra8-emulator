//! The 16-bit special data and branch-exchange block (0x4400-0x47FF): ADD
//! and MOV with any register (T2/T1), CMP with a high register (T2), BX and
//! BLX by register. A read of R15 here is the instruction address plus 4.
//! ADD and MOV to the PC branch without changing state; BX and BLX take
//! EPSR.T from bit 0, and BX to an EXC_RETURN value in Handler mode is an
//! exception return (src/chip/core/cpu/exception/ret.zig). FNC_RETURN is RA8EMU-18's;
//! BXNS and BLXNS (bit 2 set) belong to TrustZone and stay unclaimed, as do
//! the UNPREDICTABLE forms.
const std = @import("std");

const bti = @import("../bti.zig");

const Cpu = @import("../cpu.zig").Cpu;
const flags = @import("../flags.zig");
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const regs = @import("../regs.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    pub const op_mask: u16 = 0xFF00;
    pub const add: u16 = 0x4400;
    pub const cmp: u16 = 0x4500;
    pub const mov: u16 = 0x4600;
    /// BX and BLX keep bits [2:0] zero; bit 7 picks BLX.
    const bx_mask: u16 = 0xFF87;
    pub const bx: u16 = 0x4700;
    pub const blx: u16 = 0x4780;
};

pub const group: op.Group = .{ .name = "special_data", .decode = decode };

/// D:Rd (or N:Rn), bits [7] and [2:0].
fn first(hw1: u16) u4 {
    return @intCast(((hw1 >> 4) & 0x8) | (hw1 & 0x7));
}

fn second(hw1: u16) u4 {
    return @intCast((hw1 >> 3) & 0xF);
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2) return null;
    const hw1 = instr.hw1;
    const d = first(hw1);
    const m = second(hw1);
    return switch (hw1 & encodings.op_mask) {
        encodings.add => if (d == 15 and m == 15) null else add,
        encodings.cmp => if ((d < 8 and m < 8) or d == 15 or m == 15) null else cmp,
        encodings.mov => mov,
        else => switch (hw1 & encodings.bx_mask) {
            encodings.bx => bx,
            encodings.blx => if (m == 15) null else blx,
            else => null,
        },
    };
}

fn read(cpu: *const Cpu, instr: Instr, n: u4) u32 {
    return if (n == 15) instr.address +% 4 else cpu.regs.get(n);
}

/// ALUWritePC for R15, a plain write otherwise.
fn write(cpu: *Cpu, n: u4, value: u32) void {
    if (n == 15) cpu.regs.pc = value & ~@as(u32, 1) else cpu.regs.set(n, value);
}

/// BXWritePC / BLXWritePC: bit 0 becomes EPSR.T, the rest the PC, and an
/// EXC_RETURN value in Handler mode is an exception return.
fn exchange(cpu: *Cpu, value: u32) void {
    cpu.regs.bxWritePc(value);
}

fn add(cpu: *Cpu, instr: Instr) op.Error!void {
    const d = first(instr.hw1);
    const result = read(cpu, instr, d) +% read(cpu, instr, second(instr.hw1));
    if (d == 13) {
        const limit = cpu.regs.spLimit();
        if (limit != 0 and result < limit) return error.StackOverflow;
    }
    write(cpu, d, result);
}

fn cmp(cpu: *Cpu, instr: Instr) op.Error!void {
    const x = read(cpu, instr, first(instr.hw1));
    const y = read(cpu, instr, second(instr.hw1));
    flags.setNZCV(&cpu.regs, flags.addWithCarry(x, ~y, true));
}

fn mov(cpu: *Cpu, instr: Instr) op.Error!void {
    write(cpu, first(instr.hw1), read(cpu, instr, second(instr.hw1)));
}

fn bx(cpu: *Cpu, instr: Instr) op.Error!void {
    const rm = second(instr.hw1);
    const target = read(cpu, instr, rm);
    exchange(cpu, target);
    if (cpu.regs.exc_return == null and cpu.regs.fnc_return == null) {
        bti.setForBranch(&cpu.regs, rm, cpu.profile.pacbti);
    }
}

fn blx(cpu: *Cpu, instr: Instr) op.Error!void {
    const target = cpu.regs.get(second(instr.hw1));
    cpu.regs.set(14, (instr.address +% 2) | 1);
    exchange(cpu, target);
    if (cpu.regs.exc_return == null and cpu.regs.fnc_return == null) bti.setForCall(&cpu.regs, cpu.profile.pacbti);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const test_flags = chip_root.core.cpu.flags;

const special_data = @This();

const thumb = test_regs.xpsr_bits.thumb;

fn run(cpu: *test_Cpu, address: u32, hw1: u16) !void {
    const instr: test_Instr = .{ .address = address, .hw1 = hw1, .size = 2 };
    const exec = special_data.group.decode(instr) orelse return error.NotClaimed;
    cpu.regs.pc = address + 2; // as Cpu.step leaves it before exec
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = thumb } };
}

test "mov r4, r2 (0x4614) copies without touching flags" {
    var cpu = fresh();
    cpu.regs.xpsr |= test_flags.bits.z;
    cpu.regs.low[2] = 0x1234;
    try run(&cpu, 0x020c003e, 0x4614);
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.regs.low[4]);
    try std.testing.expectEqual(thumb | test_flags.bits.z, cpu.regs.xpsr);
}

test "mov r8, r1 and mov r0, r12 reach the high registers" {
    var cpu = fresh();
    cpu.regs.low[1] = 7;
    try run(&cpu, 0, 0x4688);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.get(8));
    cpu.regs.set(12, 9);
    try run(&cpu, 0, 0x4660);
    try std.testing.expectEqual(@as(u32, 9), cpu.regs.low[0]);
}

test "mov r0, pc reads the address plus 4" {
    var cpu = fresh();
    try run(&cpu, 0x1000, 0x4678);
    try std.testing.expectEqual(@as(u32, 0x1004), cpu.regs.low[0]);
}

test "add pc, r0 branches and keeps the T bit" {
    var cpu = fresh();
    cpu.regs.low[0] = 0x10;
    try run(&cpu, 0x1000, 0x4487);
    try std.testing.expectEqual(@as(u32, 0x1014), cpu.regs.pc);
    try std.testing.expectEqual(thumb, cpu.regs.xpsr);
}

test "add r9, r9, r3 wraps" {
    var cpu = fresh();
    cpu.regs.set(9, 0xFFFF_FFFF);
    cpu.regs.low[3] = 2;
    try run(&cpu, 0, 0x4499);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.get(9));
}

test "cmp r8, r1 sets flags" {
    var cpu = fresh();
    cpu.regs.set(8, 1);
    cpu.regs.low[1] = 2;
    try run(&cpu, 0, 0x4588);
    try std.testing.expectEqual(thumb | test_flags.bits.n, cpu.regs.xpsr);
}

test "bx lr returns and takes T from bit 0" {
    var cpu = fresh();
    cpu.regs.set(14, 0x2001);
    try run(&cpu, 0x1000, 0x4770);
    try std.testing.expectEqual(@as(u32, 0x2000), cpu.regs.pc);
    try std.testing.expectEqual(thumb, cpu.regs.xpsr);
    cpu.regs.set(14, 0x3000);
    try run(&cpu, 0x1000, 0x4770);
    try std.testing.expectEqual(@as(u32, 0x3000), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & thumb);
}

test "blx r3 links past itself and jumps" {
    var cpu = fresh();
    cpu.regs.low[3] = 0x4001;
    try run(&cpu, 0x1000, 0x4798);
    try std.testing.expectEqual(@as(u32, 0x1003), cpu.regs.get(14));
    try std.testing.expectEqual(@as(u32, 0x4000), cpu.regs.pc);
}

test "blx lr reads the old lr" {
    var cpu = fresh();
    cpu.regs.set(14, 0x5001);
    try run(&cpu, 0x1000, 0x47F0);
    try std.testing.expectEqual(@as(u32, 0x5000), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x1003), cpu.regs.get(14));
}

test "UNPREDICTABLE, BXNS/BLXNS and neighbours are not claimed" {
    for ([_]u16{ 0x44FF, 0x4511, 0x45F8, 0x478F, 0x47FF, 0x4774, 0x4784, 0x43FF, 0x4800 }) |hw1| {
        try std.testing.expect(special_data.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}

test "BX with FNC_RETURN does not arm EPSR.B under BTI" {
    var cpu = fresh();
    cpu.regs.control = test_regs.control_bits.bti_en;
    cpu.regs.low[0] = 0xFEFF_FFFF;
    try run(&cpu, 0x1000, 0x4700); // bx r0
    try std.testing.expectEqual(@as(?u32, 0xFEFF_FFFF), cpu.regs.fnc_return);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & test_regs.xpsr_bits.bti);
}

test "add sp, rm with a negative offset faults StackOverflow across MSPLIM" {
    var cpu = fresh();
    cpu.regs.msp = 0x2000_0200;
    cpu.regs.msplim = 0x2000_0100;
    cpu.regs.set(2, 0xFFFF_FE80); // -0x180
    // add sp, r2 -> 0x4495 (DN=1, Rm=2, Rdn=5 -> d=13)
    try std.testing.expectError(error.StackOverflow, run(&cpu, 0, 0x4495));
    try std.testing.expectEqual(@as(u32, 0x2000_0200), cpu.regs.msp);
}
