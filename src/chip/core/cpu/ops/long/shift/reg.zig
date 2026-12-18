//! Armv8.1-M scalar long shifts by a register: LSLL and ASRL (T1).
//!
//! The same register pair as the immediate forms in long_shift.zig: RdaLo
//! even, RdaHi odd, the 64-bit value RdaHi:RdaLo shifted and written back.
//! The amount is the signed bottom byte of Rm, -128 to 127. LSLL shifts
//! left for a positive amount and logically right for a negative one; ASRL
//! shifts arithmetically right for a positive amount and left for a
//! negative one. A shift of 64 or more empties the pair, or fills it with
//! the sign bit for an arithmetic right shift. Neither writes the flags.
//!
//!   hw1 = 1110 1010 0101 RdaLo[3:1] 0
//!   hw2 = Rm RdaHi[3:1] 1 00 type 1101, type 00 LSLL, 10 ASRL
//!
//! Like the immediate forms these sit in ORRS-with-SP space that an
//! Armv8.0-M core reads as ORRS; this group claims them (RA8EMU-138).
//! Left unclaimed: RdaHi = 0b1111 (UQRSHL and SQRSHR,
//! RA8EMU-137), hw1 bit 0 set (UQRSHLL and SQRSHRL, RA8EMU-139), type 01
//! and 11, hw2 bits 7:6 set, and the UNPREDICTABLE Rm of SP, PC, RdaLo or
//! RdaHi.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const Kind = enum { lsll, asrl };

pub const Fields = struct {
    lo: u4,
    hi: u4,
    rm: u4,
    kind: Kind,
};

pub const group: op.Group = .{ .name = "long_shift_reg", .decode = decode, .oracle = true };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4) return null;
    if (instr.hw1 & 0xFFF1 != 0xEA50) return null;
    if (instr.hw2 & 0x01CF != 0x010D) return null;
    const hi: u4 = @intCast((instr.hw2 >> 8) & 0xF);
    if (hi == 0xF or hi == 0xD) return null;
    const kind: Kind = switch ((instr.hw2 >> 4) & 0x3) {
        0b00 => .lsll,
        0b10 => .asrl,
        else => return null,
    };
    const lo: u4 = @intCast(instr.hw1 & 0xE);
    const rm: u4 = @intCast(instr.hw2 >> 12);
    if (rm == 13 or rm == 15 or rm == lo or rm == hi) return null;
    return .{ .lo = lo, .hi = hi, .rm = rm, .kind = kind };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

/// `value` shifted the way `kind` says by the signed byte `amount`.
pub fn shift(kind: Kind, value: u64, amount: i8) u64 {
    const n: u8 = @abs(amount);
    const right = switch (kind) {
        .lsll => amount < 0,
        .asrl => amount >= 0,
    };
    if (!right) return if (n >= 64) 0 else value << @intCast(n);
    if (kind == .lsll) return if (n >= 64) 0 else value >> @intCast(n);
    const signed: i64 = @bitCast(value);
    return @bitCast(signed >> @intCast(@min(n, 63)));
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const value = (@as(u64, cpu.regs.get(f.hi)) << 32) | cpu.regs.get(f.lo);
    const amount: i8 = @bitCast(@as(u8, @truncate(cpu.regs.get(f.rm))));
    const result = shift(f.kind, value, amount);
    cpu.regs.set(f.lo, @truncate(result));
    cpu.regs.set(f.hi, @truncate(result >> 32));
}

const chip_self = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const long_shift_reg = @This();

const table = chip_root.core.cpu.ops.table;

/// lsll r2, r3, r4 and asrl r2, r3, r4, as arm-none-eabi-as encodes them.
const lsll_hw2: u16 = 0x430D;

const asrl_hw2: u16 = 0x432D;

fn wide(hw1: u16, hw2: u16) chip_root.core.cpu.instr.Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

/// Runs the op on r2:r3 = lo:hi shifted by r4, with a known xPSR; returns
/// hi:lo and checks r4 and the flags are untouched.
fn run(hw2: u16, value: u64, amount: u32) !u64 {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[2] = @truncate(value);
    cpu.regs.low[3] = @truncate(value >> 32);
    cpu.regs.low[4] = amount;
    cpu.regs.xpsr = 0xF100_0000;
    const instr = wide(0xEA52, hw2);
    const t_exec = long_shift_reg.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0xF100_0000), cpu.regs.xpsr);
    try std.testing.expectEqual(amount, cpu.regs.low[4]);
    return (@as(u64, cpu.regs.low[3]) << 32) | cpu.regs.low[2];
}

test "lsll r2, r3, r4 decodes its registers" {
    const f = long_shift_reg.fields(wide(0xEA52, lsll_hw2)).?;
    try std.testing.expectEqual(@as(u4, 2), f.lo);
    try std.testing.expectEqual(@as(u4, 3), f.hi);
    try std.testing.expectEqual(@as(u4, 4), f.rm);
    try std.testing.expectEqual(long_shift_reg.Kind.lsll, f.kind);
    try std.testing.expectEqual(long_shift_reg.Kind.asrl, long_shift_reg.fields(wide(0xEA52, asrl_hw2)).?.kind);
}

test "lsll shifts left for a positive amount and right for a negative one" {
    try std.testing.expectEqual(@as(u64, 0xF_0000_0000), try run(lsll_hw2, 0xF000_0000, 4));
    try std.testing.expectEqual(@as(u64, 0x0800_0000_0000_0000), try run(lsll_hw2, 0x8000_0000_0000_0000, 0xFFFF_FFFC));
}

test "asrl shifts right with the sign for a positive amount and left for a negative one" {
    try std.testing.expectEqual(@as(u64, 0xF800_0000_0000_0000), try run(asrl_hw2, 0x8000_0000_0000_0000, 4));
    try std.testing.expectEqual(@as(u64, 0x10), try run(asrl_hw2, 1, 0xFFFF_FFFC));
}

test "only the bottom byte of Rm counts, and zero leaves the pair alone" {
    try std.testing.expectEqual(@as(u64, 0x10), try run(lsll_hw2, 1, 0x0000_0104));
    try std.testing.expectEqual(@as(u64, 0x1234_5678_9ABC_DEF0), try run(asrl_hw2, 0x1234_5678_9ABC_DEF0, 0x100));
}

test "a shift of 64 or more empties the pair or fills it with the sign" {
    try std.testing.expectEqual(@as(u64, 0), try run(lsll_hw2, ~@as(u64, 0), 64));
    try std.testing.expectEqual(@as(u64, 0), try run(lsll_hw2, ~@as(u64, 0), 0x80));
    try std.testing.expectEqual(~@as(u64, 0), try run(asrl_hw2, 0x8000_0000_0000_0000, 100));
    try std.testing.expectEqual(@as(u64, 0), try run(asrl_hw2, 0x7FFF_FFFF_FFFF_FFFF, 127));
    try std.testing.expectEqual(@as(u64, 0), try run(asrl_hw2, ~@as(u64, 0), 0xC0));
}

test "the forms this group leaves alone" {
    const left = [_][2]u16{
        .{ 0xEA52, 0x4F0D }, // RdaHi 1111: UQRSHL
        .{ 0xEA53, 0x430D }, // hw1 bit 0 set: UQRSHLL
        .{ 0xEA52, 0x431D }, // type 01
        .{ 0xEA52, 0x433D }, // type 11
        .{ 0xEA52, 0x434D }, // hw2 bit 6 set
        .{ 0xEA52, 0x438D }, // hw2 bit 7 set
        .{ 0xEA52, 0xD30D }, // Rm = SP
        .{ 0xEA52, 0xF30D }, // Rm = PC
        .{ 0xEA52, 0x230D }, // Rm = RdaLo
        .{ 0xEA52, 0x330D }, // Rm = RdaHi
        .{ 0xEA52, 0x134F }, // the immediate form
    };
    for (left) |pair| {
        try std.testing.expect(long_shift_reg.group.decode(wide(pair[0], pair[1])) == null);
    }
}

test "no earlier group claims the register forms" {
    for (table.groups) |g| {
        if (g.decode(wide(0xEA52, lsll_hw2)) == null) continue;
        try std.testing.expectEqualStrings("long_shift_reg", g.name);
        break;
    }
}

test "the group has a lockstep oracle" {
    try std.testing.expect(long_shift_reg.group.oracle);
}

test "seam port: asrl r2, r3, r12 reads the amount and leaves Rm alone" {
    var cpu: chip_root.core.cpu.cpu.Cpu = .{ .bus = undefined };
    cpu.regs.low[3] = 0x8000_0000;
    cpu.regs.set(12, 4);
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = 0xEA52, .hw2 = 0xC32D, .size = 4 };
    const t_exec = chip_self.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0xF800_0000), cpu.regs.low[3]);
    try std.testing.expectEqual(@as(u32, 4), cpu.regs.get(12));
}
