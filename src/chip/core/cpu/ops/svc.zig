//! SVC (T1), the supervisor call: exception 11, taken once the instruction
//! retires, so the stacked return address is the next instruction and the
//! stacked IT state has already moved past it.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const group: op.Group = .{ .name = "svc", .decode = decode, .oracle = false };

pub const exception_number = 11;

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & 0xFF00 != 0xDF00) return null;
    return call;
}

fn call(cpu: *Cpu, _: Instr) op.Error!void {
    cpu.raised = exception_number;
}

const svc = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

fn claims(hw1: u16) bool {
    return svc.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) != null;
}

test "SVC claims every immediate and nothing beside it" {
    try std.testing.expect(claims(0xDF00));
    try std.testing.expect(claims(0xDFAB));
    try std.testing.expect(claims(0xDFFF));
    try std.testing.expect(!claims(0xDE00)); // UDF
    try std.testing.expect(!claims(0xDD00)); // BLE
    try std.testing.expect(svc.group.decode(.{ .address = 0, .hw1 = 0xDF00, .hw2 = 0, .size = 4 }) == null);
}

test "SVC raises exception 11 for the core to take once it retires" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const exec = svc.group.decode(.{ .address = 0, .hw1 = 0xDF05, .size = 2 }).?;
    try exec(&cpu, .{ .address = 0, .hw1 = 0xDF05, .size = 2 });
    try std.testing.expectEqual(@as(?chip_root.core.cpu.exception.entry.Number, 11), cpu.raised);
    try std.testing.expectEqual(fixture.code, cpu.regs.pc);
}

test "SVC has no lockstep oracle" {
    try std.testing.expect(!svc.group.oracle);
}
