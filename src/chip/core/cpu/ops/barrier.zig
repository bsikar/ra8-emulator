//! Barriers: DSB, DMB and ISB (T1), any option.
//!
//! The Zig core runs one access at a time, in program order, and fetches each
//! instruction fresh from the bus, so every barrier is already satisfied by
//! the time it runs: none of them change state. SSBB and PSSBB are DSB with
//! options 0b0000 and 0b0100 and come along with it. A second core sharing
//! memory steps in turn with this one (RA8EMU-14 proves exclusives across
//! the two), which keeps that true there as well.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    pub const hw1: u16 = 0xF3BF;
    /// hw2 with the 4-bit option masked off.
    pub const option_mask: u16 = 0xFFF0;
    pub const dsb: u16 = 0x8F40;
    pub const dmb: u16 = 0x8F50;
    pub const isb: u16 = 0x8F60;
};

pub const group: op.Group = .{ .name = "barrier", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 != encodings.hw1) return null;
    return switch (instr.hw2 & encodings.option_mask) {
        encodings.dsb, encodings.dmb, encodings.isb => satisfied,
        else => null,
    };
}

fn satisfied(cpu: *Cpu, instr: Instr) op.Error!void {
    _ = cpu;
    _ = instr;
}

const bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const barrier = @This();

fn none(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
    _ = ctx;
    _ = address;
    _ = into;
    return bus.Error.Unmapped;
}

fn noneWrite(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
    _ = ctx;
    _ = address;
    _ = from;
    return bus.Error.Unmapped;
}

fn wide(hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = 0xF3BF, .hw2 = hw2, .size = 4 };
}

test "dsb, dmb and isb with every option run and change nothing" {
    var dummy: u8 = 0;
    var cpu: test_Cpu = .{ .bus = .{ .ctx = &dummy, .vtable = &.{ .read = none, .write = noneWrite } } };
    cpu.regs.low[0] = 7;
    cpu.regs.xpsr = 0x2100_0000;
    const before = cpu.regs;
    for ([_]u16{ 0x8F40, 0x8F50, 0x8F60 }) |kind| {
        for (0..16) |option| {
            const instr = wide(kind | @as(u16, @intCast(option)));
            const exec = barrier.group.decode(instr) orelse return error.NotClaimed;
            try exec(&cpu, instr);
        }
    }
    try std.testing.expectEqual(before, cpu.regs);
}

test "leaves the hint space, CLREX and other wide encodings alone" {
    const unclaimed = [_]test_Instr{
        .{ .address = 0, .hw1 = 0xF3AF, .hw2 = 0x8000, .size = 4 }, // nop.w
        wide(0x8F2F), // clrex
        wide(0x8F70),
        wide(0x8E4F),
        .{ .address = 0, .hw1 = 0xF3BF, .size = 2 },
    };
    for (unclaimed) |instr| {
        try std.testing.expect(barrier.group.decode(instr) == null);
    }
}
