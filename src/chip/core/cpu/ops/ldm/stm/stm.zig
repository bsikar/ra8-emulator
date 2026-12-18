//! Load and store multiple, 16-bit (T1): STM Rn!, {list} and LDM Rn{!},
//! {list}, increment after, over r0..r7.
//!
//! Registers go lowest-numbered at the lowest address. An empty list is
//! UNPREDICTABLE, so the group leaves it unclaimed. STM always writes back.
//! LDM writes back only when Rn is not in the list; when it is, the loaded
//! value wins. STM with Rn in the list stores Rn's value before the
//! instruction.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const wide = @import("wide.zig");

pub const encodings = struct {
    /// Bits [15:11] of the first halfword.
    pub const mask: u16 = 0xF800;
    pub const stm_t1: u16 = 0xC000;
    pub const ldm_t1: u16 = 0xC800;
};

pub const group: op.Group = .{ .name = "ldm_stm", .decode = decode };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2 or instr.hw1 & 0xFF == 0) return null;
    return switch (instr.hw1 & encodings.mask) {
        encodings.stm_t1 => stm,
        encodings.ldm_t1 => ldm,
        else => null,
    };
}

/// The base register, bits [10:8].
pub fn base(hw1: u16) u4 {
    return @intCast((hw1 >> 8) & 7);
}

fn stm(cpu: *Cpu, instr: Instr) op.Error!void {
    const rn = base(instr.hw1);
    const registers: u8 = @truncate(instr.hw1);
    var address = cpu.regs.get(rn);
    try alignment.memA(address, 4);
    for (0..8) |i| {
        if (registers & (@as(u8, 1) << @intCast(i)) == 0) continue;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, cpu.regs.get(@intCast(i)), .little);
        try cpu.bus.write(address, &bytes);
        address +%= 4;
    }
    cpu.regs.set(rn, address);
}

fn ldm(cpu: *Cpu, instr: Instr) op.Error!void {
    const rn = base(instr.hw1);
    const registers: u8 = @truncate(instr.hw1);
    var values: [8]u32 = undefined;
    var address = cpu.regs.get(rn);
    try alignment.memA(address, 4);
    for (0..8) |i| {
        if (registers & (@as(u8, 1) << @intCast(i)) == 0) continue;
        values[i] = try cpu.bus.readWord(address);
        address +%= 4;
    }
    if (registers & (@as(u8, 1) << @intCast(rn)) == 0) cpu.regs.set(rn, address);
    for (0..8) |i| {
        if (registers & (@as(u8, 1) << @intCast(i)) != 0) cpu.regs.set(@intCast(i), values[i]);
    }
}

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const ldm_stm = @This();

/// 64 bytes of RAM at 0x2000_0000.
const Ram = struct {
    const ram_base: u32 = 0x2000_0000;
    bytes: [64]u8 = @splat(0),

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn slot(self: *Ram, address: u32, len: usize) test_bus.Error![]u8 {
        if (address < ram_base or address - ram_base + len > self.bytes.len) return test_bus.Error.Unmapped;
        return self.bytes[address - ram_base ..][0..len];
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(into, try self.slot(address, into.len));
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(try self.slot(address, from.len), from);
    }
};

fn run(cpu: *test_Cpu, hw1: u16) !void {
    const instr: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = hw1, .size = 2 };
    const exec = ldm_stm.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "stm r1!, {r2, r4} stores lowest first and writes back" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.ram_base + 8;
    cpu.regs.low[2] = 0x2222_2222;
    cpu.regs.low[4] = 0x4444_4444;
    try run(&cpu, 0xC114);
    try std.testing.expectEqual(@as(u32, 0x2222_2222), std.mem.readInt(u32, ram.bytes[8..12], .little));
    try std.testing.expectEqual(@as(u32, 0x4444_4444), std.mem.readInt(u32, ram.bytes[12..16], .little));
    try std.testing.expectEqual(Ram.ram_base + 16, cpu.regs.low[1]);
}

test "ldm r0!, {r1, r2} loads and writes back when the base is not listed" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    std.mem.writeInt(u32, ram.bytes[0..4], 0xAAAA_0001, .little);
    std.mem.writeInt(u32, ram.bytes[4..8], 0xBBBB_0002, .little);
    cpu.regs.low[0] = Ram.ram_base;
    try run(&cpu, 0xC806);
    try std.testing.expectEqual(@as(u32, 0xAAAA_0001), cpu.regs.low[1]);
    try std.testing.expectEqual(@as(u32, 0xBBBB_0002), cpu.regs.low[2]);
    try std.testing.expectEqual(Ram.ram_base + 8, cpu.regs.low[0]);
}

test "ldm r0, {r0, r3} keeps the loaded base and skips writeback" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    std.mem.writeInt(u32, ram.bytes[0..4], 0x1234_0000, .little);
    std.mem.writeInt(u32, ram.bytes[4..8], 0x0000_5678, .little);
    cpu.regs.low[0] = Ram.ram_base;
    try run(&cpu, 0xC809);
    try std.testing.expectEqual(@as(u32, 0x1234_0000), cpu.regs.low[0]);
    try std.testing.expectEqual(@as(u32, 0x0000_5678), cpu.regs.low[3]);
}

test "an empty list and the 32-bit space stay unclaimed" {
    const empty: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = 0xC800, .size = 2 };
    try std.testing.expect(ldm_stm.group.decode(empty) == null);
    const t_wide: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = 0xC0FF, .hw2 = 0, .size = 4 };
    try std.testing.expect(ldm_stm.group.decode(t_wide) == null);
}
