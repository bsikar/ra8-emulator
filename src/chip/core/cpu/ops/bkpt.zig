//! BKPT (T1), the software breakpoint. It never runs: the core takes the
//! debug event it raises (exception/debug_event.zig), so the PC is left on
//! the BKPT for a debugger, or stacked as the return address for the
//! handler.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const group: op.Group = .{ .name = "bkpt", .decode = decode, .oracle = false };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & 0xFF00 != 0xBE00) return null;
    return breakpoint;
}

fn breakpoint(_: *Cpu, _: Instr) op.Error!void {
    return error.Breakpoint;
}

const bkpt = @This();

fn claims(hw1: u16, size: u3) bool {
    return bkpt.group.decode(.{ .address = 0, .hw1 = hw1, .size = size }) != null;
}

test "BKPT claims every immediate and nothing beside it" {
    try std.testing.expect(claims(0xBE00, 2));
    try std.testing.expect(claims(0xBEAB, 2));
    try std.testing.expect(claims(0xBEFF, 2));
    try std.testing.expect(!claims(0xBF00, 2)); // NOP
    try std.testing.expect(!claims(0xBD00, 2)); // POP
    try std.testing.expect(!claims(0xBE00, 4));
}

test "the decode table reaches BKPT" {
    const hit = chip_root.core.cpu.decode.decode(.{ .address = 0, .hw1 = 0xBE01, .size = 2 }).?;
    try std.testing.expectEqualStrings("bkpt", hit.group);
    try std.testing.expect(!hit.oracle);
}
