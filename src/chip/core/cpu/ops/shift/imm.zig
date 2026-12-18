//! LSL, LSR and ASR by an immediate, 16-bit (T1/T2/T2). LSL #0 is MOV Rd, Rm
//! (T2). Outside an IT block they set N, Z and C (C only when something was
//! shifted); inside one they leave the flags alone.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const flags = @import("../../flags.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const shift = @import("../../shift.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// Bits [15:13] are zero and [12:11] pick the shift; 0b11 is ADD/SUB.
    pub const mask: u16 = 0xE000;
    pub const shift_imm: u16 = 0x0000;
    pub const add_sub: u16 = 0x1800;
};

pub const group: op.Group = .{ .name = "shift_imm", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & encodings.mask != encodings.shift_imm) return null;
    if (instr.hw1 & encodings.add_sub == encodings.add_sub) return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const kind: shift.Kind = @fromBackingInt(@intCast((instr.hw1 >> 11) & 0x3));
    const imm5: u5 = @intCast((instr.hw1 >> 6) & 0x1F);
    const rm: u4 = @intCast((instr.hw1 >> 3) & 0x7);
    const rd: u4 = @intCast(instr.hw1 & 0x7);
    const out = shift.shiftC(cpu.regs.get(rm), kind, shift.immAmount(kind, imm5), flags.carry(&cpu.regs));
    cpu.regs.set(rd, out.result);
    if (!flags.inItBlock(&cpu.regs)) flags.setNZC(&cpu.regs, out.result, out.carry);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_regs = chip_root.core.cpu.regs;

const test_flags = chip_root.core.cpu.flags;

const test_shift_imm = @This();

fn run(cpu: *test_Cpu, hw1: u16) !void {
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = hw1, .size = 2 };
    const t_exec = test_shift_imm.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
}

test "lsls r0, r1, #1 shifts out bit 31 into C and sets N" {
    var cpu = fresh();
    cpu.regs.low[1] = 0xC000_0000;
    try run(&cpu, 0x0048);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), cpu.regs.low[0]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb | test_flags.bits.n | test_flags.bits.c, cpu.regs.xpsr);
}

test "movs r2, r3 (lsl #0) sets N and Z and keeps C" {
    var cpu = fresh();
    cpu.regs.xpsr |= test_flags.bits.c | test_flags.bits.v;
    try run(&cpu, 0x001A);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try std.testing.expectEqual(
        test_regs.xpsr_bits.thumb | test_flags.bits.z | test_flags.bits.c | test_flags.bits.v,
        cpu.regs.xpsr,
    );
}

test "lsrs and asrs #0 shift by 32" {
    var cpu = fresh();
    cpu.regs.low[1] = 0x8000_0000;
    try run(&cpu, 0x0808); // lsrs r0, r1, #32
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[0]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb | test_flags.bits.z | test_flags.bits.c, cpu.regs.xpsr);
    try run(&cpu, 0x100A); // asrs r2, r1, #32
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.low[2]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb | test_flags.bits.n | test_flags.bits.c, cpu.regs.xpsr);
}

test "inside an IT block the flags stay put" {
    var cpu = fresh();
    cpu.regs.xpsr |= 1 << 12;
    cpu.regs.low[1] = 0xC000_0000;
    try run(&cpu, 0x0048);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), cpu.regs.low[0]);
    try std.testing.expectEqual(test_regs.xpsr_bits.thumb | (1 << 12), cpu.regs.xpsr);
}

test "add/sub and other encodings are not claimed" {
    for ([_]u16{ 0x1800, 0x1C00, 0x1E00, 0x2000, 0x4000 }) |hw1| {
        try std.testing.expect(test_shift_imm.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}
