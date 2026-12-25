//! TBB and TBH (T1): branch forward by twice an unsigned byte or halfword read
//! from a table at Rn + Rm (TBB) or Rn + Rm * 2 (TBH). Rn may be the PC, which
//! reads as the instruction's address plus 4, so a table can sit straight
//! after the instruction. Rn = SP and Rm = SP or PC are UNPREDICTABLE and are
//! left unclaimed.
const std = @import("std");

const alignment = @import("../../alignment.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");
const ram_mod = @import("../../exception/test_ram.zig");

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xFFF0;
    pub const hw1: u16 = 0xE8D0;
    pub const hw2_mask: u16 = 0xFFE0;
    pub const hw2: u16 = 0xF000;
    /// Set for TBH.
    pub const half: u16 = 1 << 4;
};

const sp: u16 = 13;
const pc: u16 = 15;

pub const group: op.Group = .{ .name = "table_branch", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const rn = instr.hw1 & 0xF;
    const rm = instr.hw2 & 0xF;
    if (rn == sp or rm == sp or rm == pc) return null;
    return run;
}

pub fn isHalf(instr: Instr) bool {
    return instr.hw2 & encodings.half != 0;
}

/// Where the table entry the instruction reads sits.
pub fn entry(cpu: *const Cpu, instr: Instr) u32 {
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const rm: u4 = @intCast(instr.hw2 & 0xF);
    const base = if (rn == pc) instr.address +% 4 else cpu.regs.get(rn);
    const index = cpu.regs.get(rm);
    return base +% if (isHalf(instr)) index << 1 else index;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const at = entry(cpu, instr);
    var halfwords: u32 = undefined;
    if (isHalf(instr)) {
        try alignment.memU(cpu.bus, at, 2);
        halfwords = try cpu.bus.readHalf(at);
    } else {
        var byte: [1]u8 = undefined;
        try cpu.bus.read(at, &byte);
        halfwords = byte[0];
    }
    cpu.regs.pc = instr.address +% 4 +% (halfwords << 1);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const table_branch = @This();

const here: u32 = ram_mod.code;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = here, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const exec = table_branch.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    cpu.regs.pc = here + 4;
    try exec(cpu, wide(hw1, hw2));
}

test "tbb [pc, r1] reads the byte table straight after it, the CDC encoding" {
    var ram: ram_mod.Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    ram.putWord(here + 4, 0x0C08_0402); // entries 2, 4, 8, 12
    cpu.regs.low[1] = 2;
    try test_run(&cpu, 0xE8DF, 0xF001);
    try std.testing.expectEqual(here + 4 + 16, cpu.regs.pc);
    cpu.regs.low[1] = 0;
    try test_run(&cpu, 0xE8DF, 0xF001);
    try std.testing.expectEqual(here + 4 + 4, cpu.regs.pc);
}

test "tbh [r2, r3, lsl #1] scales the index and reads a halfword" {
    var ram: ram_mod.Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    const table = ram_mod.base + 0x200;
    ram.putHalf(table + 6, 0x0123);
    cpu.regs.low[2] = table;
    cpu.regs.low[3] = 3;
    try test_run(&cpu, 0xE8D2, 0xF013);
    try std.testing.expectEqual(here + 4 + 0x246, cpu.regs.pc);
}

test "entry adds Rm, or Rm * 2 for TBH, to Rn" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.low[4] = 0x1000;
    cpu.regs.low[5] = 7;
    try std.testing.expectEqual(@as(u32, 0x1007), table_branch.entry(&cpu, wide(0xE8D4, 0xF005)));
    try std.testing.expectEqual(@as(u32, 0x100E), table_branch.entry(&cpu, wide(0xE8D4, 0xF015)));
}

test "unclaimed: Rn = SP, Rm = SP or PC, other hw2 bits, 16-bit" {
    try std.testing.expect(table_branch.group.decode(wide(0xE8DD, 0xF001)) == null);
    try std.testing.expect(table_branch.group.decode(wide(0xE8D1, 0xF00D)) == null);
    try std.testing.expect(table_branch.group.decode(wide(0xE8D1, 0xF00F)) == null);
    try std.testing.expect(table_branch.group.decode(wide(0xE8D1, 0xF041)) == null); // LDREXB
    try std.testing.expect(table_branch.group.decode(wide(0xE8D1, 0x0F01)) == null);
    const narrow: test_Instr = .{ .address = here, .hw1 = 0xE8DF, .size = 2 };
    try std.testing.expect(table_branch.group.decode(narrow) == null);
}

test "tbh at an odd address faults when CCR.UNALIGN_TRP is set" {
    var ram: ram_mod.Ram = .{};
    ram.putWord(chip_root.core.memmap.scb.ccr, 1 << 3);
    var cpu = try ram_mod.boot(&ram);
    cpu.regs.set(0, ram_mod.base + 0x101);
    cpu.regs.set(1, 0);
    try std.testing.expectError(error.Unaligned, test_run(&cpu, 0xE8D0, 0xF011));
}
