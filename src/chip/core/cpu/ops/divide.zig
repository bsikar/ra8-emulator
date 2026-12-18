//! SDIV and UDIV (T1): Rd = Rn / Rm, rounding toward zero. Neither touches
//! the flags. A zero divisor gives 0 unless CCR.DIV_0_TRP asks for UsageFault.
//! SDIV of INT_MIN by -1
//! wraps to INT_MIN. SP or PC in any field is UNPREDICTABLE and left
//! unclaimed, so the core stops rather than guess.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const memmap = @import("../../memmap.zig");
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    /// hw1 with Rn ([3:0]) masked out.
    pub const hw1_mask: u16 = 0xFFF0;
    pub const sdiv: u16 = 0xFB90;
    pub const udiv: u16 = 0xFBB0;
    /// hw2 with Rd ([11:8]) and Rm ([3:0]) masked out.
    pub const hw2_mask: u16 = 0xF0F0;
    pub const hw2_fixed: u16 = 0xF0F0;
};

pub const group: op.Group = .{ .name = "divide", .decode = decode };

/// The three registers an encoding names.
pub const Fields = struct { rd: u4, rn: u4, rm: u4 };

pub fn fields(instr: Instr) Fields {
    return .{
        .rd = @intCast((instr.hw2 >> 8) & 0xF),
        .rn = @intCast(instr.hw1 & 0xF),
        .rm = @intCast(instr.hw2 & 0xF),
    };
}

fn unpredictable(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw2 & encodings.hw2_mask != encodings.hw2_fixed) return null;
    const f = fields(instr);
    if (unpredictable(f.rd) or unpredictable(f.rn) or unpredictable(f.rm)) return null;
    return switch (instr.hw1 & encodings.hw1_mask) {
        encodings.sdiv => sdiv,
        encodings.udiv => udiv,
        else => null,
    };
}

/// Signed quotient toward zero; 0 for a zero divisor.
pub fn signedQuotient(n: u32, m: u32) u32 {
    if (m == 0) return 0;
    const a: i32 = @bitCast(n);
    const b: i32 = @bitCast(m);
    if (a == @as(i32, @bitCast(@as(u32, 0x8000_0000))) and b == -1) return n;
    return @bitCast(@divTrunc(a, b));
}

/// Unsigned quotient; 0 for a zero divisor.
pub fn unsignedQuotient(n: u32, m: u32) u32 {
    return if (m == 0) 0 else n / m;
}

fn sdiv(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr);
    cpu.regs.set(f.rd, signedQuotient(cpu.regs.get(f.rn), cpu.regs.get(f.rm)));
}

fn udiv(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr);
    cpu.regs.set(f.rd, unsignedQuotient(cpu.regs.get(f.rn), cpu.regs.get(f.rm)));
}

/// Whether this divide raises DIVBYZERO under the active CCR.
pub fn traps(cpu: *const Cpu, instr: Instr) bool {
    const f = fields(instr);
    if (cpu.regs.get(f.rm) != 0) return false;
    return (cpu.bus.readWord(memmap.scb.ccr) catch 0) & div_0_trp != 0;
}

const div_0_trp: u32 = 1 << 4;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const divide = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = divide.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb | 0xF000_0000 } };
}

test "udiv r6, r0, r1 is the blink_hal encoding and truncates" {
    var cpu = fresh();
    cpu.regs.low[0] = 100;
    cpu.regs.low[1] = 7;
    try run(&cpu, 0xFBB0, 0xF6F1);
    try std.testing.expectEqual(@as(u32, 14), cpu.regs.low[6]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb | 0xF000_0000, cpu.regs.xpsr);
}

test "udiv treats operands as unsigned" {
    try std.testing.expectEqual(@as(u32, 0x7FFF_FFFF), divide.unsignedQuotient(0xFFFF_FFFF, 2));
}

test "sdiv r2, r3, r4 rounds toward zero" {
    var cpu = fresh();
    cpu.regs.low[3] = @bitCast(@as(i32, -7));
    cpu.regs.low[4] = 2;
    try run(&cpu, 0xFB93, 0xF2F4);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -3))), cpu.regs.low[2]);
}

test "a zero divisor gives zero with DIV_0_TRP clear" {
    try std.testing.expectEqual(@as(u32, 0), divide.unsignedQuotient(5, 0));
    try std.testing.expectEqual(@as(u32, 0), divide.signedQuotient(5, 0));
}

test "sdiv of INT_MIN by -1 wraps to INT_MIN" {
    try std.testing.expectEqual(@as(u32, 0x8000_0000), divide.signedQuotient(0x8000_0000, 0xFFFF_FFFF));
}

test "SP or PC in a field and a wrong hw2 stay unclaimed" {
    try std.testing.expect(divide.group.decode(wide(0xFBB0, 0xFDF1)) == null);
    try std.testing.expect(divide.group.decode(wide(0xFBBF, 0xF6F1)) == null);
    try std.testing.expect(divide.group.decode(wide(0xFBB0, 0xF6FD)) == null);
    try std.testing.expect(divide.group.decode(wide(0xFBB0, 0x06F1)) == null);
}
