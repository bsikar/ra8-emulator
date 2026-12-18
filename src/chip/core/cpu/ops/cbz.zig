//! CBZ and CBNZ (T1): branch forward by i:imm5:'0' when Rn is (or is not)
//! zero. Flags are untouched. The target is relative to the PC the
//! instruction sees, its own address plus 4. Inside an IT block either form
//! is UNPREDICTABLE; IT itself arrives later in RA8EMU-13.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xF500;
    pub const cb: u16 = 0xB100;
    /// Set for CBNZ.
    pub const nonzero: u16 = 1 << 11;
};

pub const group: op.Group = .{ .name = "cbz", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.cb) return null;
    return run;
}

/// The byte offset an encoding branches by: i:imm5:'0', 0 to 126.
pub fn offset(hw1: u16) u32 {
    const imm5: u32 = (hw1 >> 3) & 0x1F;
    const i: u32 = (hw1 >> 9) & 1;
    return (i << 6) | (imm5 << 1);
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const rn: u4 = @intCast(instr.hw1 & 7);
    const zero = cpu.regs.get(rn) == 0;
    const wants_nonzero = instr.hw1 & encodings.nonzero != 0;
    if (zero == wants_nonzero) return;
    cpu.regs.pc = instr.address +% 4 +% offset(instr.hw1);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const cbz = @This();

fn at(hw1: u16) test_Instr {
    return .{ .address = 0x0200_1000, .hw1 = hw1, .size = 2 };
}

fn test_run(cpu: *test_Cpu, hw1: u16) !void {
    const exec = cbz.group.decode(at(hw1)) orelse return error.NotClaimed;
    cpu.regs.pc = 0x0200_1002;
    try exec(cpu, at(hw1));
}

test "offset joins i and imm5 with a zero bit, up to 126" {
    try std.testing.expectEqual(@as(u32, 10), cbz.offset(0xB128));
    try std.testing.expectEqual(@as(u32, 126), cbz.offset(0xB3F8));
    try std.testing.expectEqual(@as(u32, 0), cbz.offset(0xB100));
}

test "cbz r0 branches when r0 is zero and falls through otherwise" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[0] = 0;
    try test_run(&cpu, 0xB128); // cbz r0, +10
    try std.testing.expectEqual(@as(u32, 0x0200_100E), cpu.regs.pc);
    cpu.regs.low[0] = 5;
    try test_run(&cpu, 0xB128);
    try std.testing.expectEqual(@as(u32, 0x0200_1002), cpu.regs.pc);
}

test "cbnz r3 branches when r3 is not zero and leaves the flags alone" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[3] = 1;
    cpu.regs.xpsr = 0x6100_0000;
    try test_run(&cpu, 0xBB03 | (2 << 3)); // cbnz r3, +68 (i=1, imm5=2)
    try std.testing.expectEqual(@as(u32, 0x0200_1000 + 4 + 68), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x6100_0000), cpu.regs.xpsr);
    cpu.regs.low[3] = 0;
    try test_run(&cpu, 0xBB13);
    try std.testing.expectEqual(@as(u32, 0x0200_1002), cpu.regs.pc);
}

test "leaves its neighbours alone" {
    for ([_]u16{ 0xB000, 0xB200, 0xB400, 0xBF00, 0xBA00 }) |hw1| {
        try std.testing.expect(cbz.group.decode(at(hw1)) == null);
    }
}
