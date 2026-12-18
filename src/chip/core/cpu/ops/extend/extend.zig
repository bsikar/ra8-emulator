//! SXTH, SXTB, UXTH and UXTB (T1): Rd = Rm with its low halfword or byte
//! sign- or zero-extended. The 16-bit forms take no rotation and set no
//! flags.
const std = @import("std");

const chip_root = @import("../../../../root.zig");

pub const b16 = @import("b16.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
pub const wide = @import("wide.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xFF00;
    pub const extend: u16 = 0xB200;
};

pub const Kind = enum(u2) { sxth, sxtb, uxth, uxtb };

pub const group: op.Group = .{ .name = "extend", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.extend) return null;
    return run;
}

/// `value` extended the way `kind` says.
pub fn apply(kind: Kind, value: u32) u32 {
    return switch (kind) {
        .sxth => @bitCast(@as(i32, @as(i16, @bitCast(@as(u16, @truncate(value)))))),
        .sxtb => @bitCast(@as(i32, @as(i8, @bitCast(@as(u8, @truncate(value)))))),
        .uxth => value & 0xFFFF,
        .uxtb => value & 0xFF,
    };
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const kind: Kind = @fromBackingInt(@intCast((instr.hw1 >> 6) & 3));
    const rm: u4 = @intCast((instr.hw1 >> 3) & 7);
    const rd: u4 = @intCast(instr.hw1 & 7);
    cpu.regs.set(rd, apply(kind, cpu.regs.get(rm)));
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_extend = @This();

fn test_run(cpu: *test_Cpu, hw1: u16) !void {
    const instr: test_Instr = .{ .address = 0, .hw1 = hw1, .size = 2 };
    const exec = test_extend.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "apply extends the low byte or halfword" {
    const cases = [_]struct { kind: test_extend.Kind, in: u32, out: u32 }{
        .{ .kind = .sxth, .in = 0x1234_8001, .out = 0xFFFF_8001 },
        .{ .kind = .sxth, .in = 0xFFFF_7FFF, .out = 0x0000_7FFF },
        .{ .kind = .sxtb, .in = 0x1234_5680, .out = 0xFFFF_FF80 },
        .{ .kind = .sxtb, .in = 0xFFFF_FF7F, .out = 0x0000_007F },
        .{ .kind = .uxth, .in = 0xFFFF_8001, .out = 0x0000_8001 },
        .{ .kind = .uxtb, .in = 0xFFFF_FF80, .out = 0x0000_0080 },
    };
    for (cases) |c| {
        try std.testing.expectEqual(c.out, test_extend.apply(c.kind, c.in));
    }
}

test "each encoding writes Rd from Rm and leaves the flags alone" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[3] = 0xABCD_EF81;
    cpu.regs.xpsr = 0x8100_0000;
    try test_run(&cpu, 0xB2DB); // uxtb r3, r3
    try std.testing.expectEqual(@as(u32, 0x81), cpu.regs.low[3]);
    cpu.regs.low[1] = 0x0000_80FF;
    try test_run(&cpu, 0xB208); // sxth r0, r1
    try std.testing.expectEqual(@as(u32, 0xFFFF_80FF), cpu.regs.low[0]);
    try test_run(&cpu, 0xB24A); // sxtb r2, r1
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[2]);
    try test_run(&cpu, 0xB28C); // uxth r4, r1
    try std.testing.expectEqual(@as(u32, 0x80FF), cpu.regs.low[4]);
    try std.testing.expectEqual(@as(u32, 0x8100_0000), cpu.regs.xpsr);
}

test "leaves its neighbours alone" {
    for ([_]u16{ 0xB100, 0xB300, 0xB000, 0xBA00 }) |hw1| {
        const instr: test_Instr = .{ .address = 0, .hw1 = hw1, .size = 2 };
        try std.testing.expect(test_extend.group.decode(instr) == null);
    }
}
