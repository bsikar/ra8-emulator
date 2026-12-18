//! REV, REV16 and REVSH (T1): byte reversal of Rm into Rd. REV swaps all
//! four bytes, REV16 swaps the bytes within each halfword, and REVSH swaps
//! the low halfword's bytes and sign-extends the result. No flags change.
//! op 0b10 of the same space is unallocated on Armv8-M and stays unclaimed.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xFF00;
    pub const reverse: u16 = 0xBA00;
};

pub const Kind = enum(u2) { rev, rev16, unallocated, revsh };

pub const group: op.Group = .{ .name = "reverse", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.reverse) return null;
    if (kindOf(instr.hw1) == .unallocated) return null;
    return run;
}

fn kindOf(hw1: u16) Kind {
    return @fromBackingInt(@intCast((hw1 >> 6) & 3));
}

/// `value` reversed the way `kind` says. `unallocated` returns it unchanged.
pub fn apply(kind: Kind, value: u32) u32 {
    return switch (kind) {
        .rev => @byteSwap(value),
        .rev16 => ((value & 0x00FF_00FF) << 8) | ((value >> 8) & 0x00FF_00FF),
        .revsh => @bitCast(@as(i32, @as(i16, @bitCast(@byteSwap(@as(u16, @truncate(value))))))),
        .unallocated => value,
    };
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const rm: u4 = @intCast((instr.hw1 >> 3) & 7);
    const rd: u4 = @intCast(instr.hw1 & 7);
    cpu.regs.set(rd, apply(kindOf(instr.hw1), cpu.regs.get(rm)));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_reverse = @This();

fn at(hw1: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .size = 2 };
}

fn test_run(cpu: *test_Cpu, hw1: u16) !void {
    const exec = test_reverse.group.decode(at(hw1)) orelse return error.NotClaimed;
    try exec(cpu, at(hw1));
}

test "apply reverses bytes per kind" {
    const cases = [_]struct { kind: test_reverse.Kind, in: u32, out: u32 }{
        .{ .kind = .rev, .in = 0x1122_3344, .out = 0x4433_2211 },
        .{ .kind = .rev16, .in = 0x1122_3344, .out = 0x2211_4433 },
        .{ .kind = .revsh, .in = 0x1122_3380, .out = 0xFFFF_8033 },
        .{ .kind = .revsh, .in = 0xFFFF_007F, .out = 0x0000_7F00 },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.out, test_reverse.apply(c.kind, c.in));
    }
}

test "each encoding writes Rd from Rm and leaves the flags alone" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[1] = 0xAABB_CCDD;
    cpu.regs.xpsr = 0x2100_0000;
    try test_run(&cpu, 0xBA08); // rev r0, r1
    try std.testing.expectEqual(@as(u32, 0xDDCC_BBAA), cpu.regs.low[0]);
    try test_run(&cpu, 0xBA4A); // rev16 r2, r1
    try std.testing.expectEqual(@as(u32, 0xBBAA_DDCC), cpu.regs.low[2]);
    try test_run(&cpu, 0xBACB); // revsh r3, r1
    try std.testing.expectEqual(@as(u32, 0xFFFF_DDCC), cpu.regs.low[3]);
    try std.testing.expectEqual(@as(u32, 0x2100_0000), cpu.regs.xpsr);
}

test "leaves the unallocated op and its neighbours alone" {
    for ([_]u16{ 0xBA80, 0xBABF, 0xB200, 0xBB00, 0xBE00 }) |hw1| {
        try std.testing.expect(test_reverse.group.decode(at(hw1)) == null);
    }
}
