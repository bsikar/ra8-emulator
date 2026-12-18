//! Load and store with a register offset, 16-bit: STR/STRH/STRB,
//! LDR/LDRH/LDRB and the sign-extending LDRSB/LDRSH [Rn, Rm] (T1). No shift
//! and no writeback. An unaligned word or halfword goes through as bytes, the
//! behaviour with CCR.UNALIGN_TRP clear; with it set the core stops (RA8EMU-85).
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const wide = @import("wide.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xFE00;
    pub const str: u16 = 0x5000;
    pub const strh: u16 = 0x5200;
    pub const strb: u16 = 0x5400;
    pub const ldrsb: u16 = 0x5600;
    pub const ldr: u16 = 0x5800;
    pub const ldrh: u16 = 0x5A00;
    pub const ldrb: u16 = 0x5C00;
    pub const ldrsh: u16 = 0x5E00;
};

pub const group: op.Group = .{ .name = "ldst_reg", .decode = decode };

/// What one encoding moves and where.
pub const Access = struct {
    rt: u3,
    address: u32,
    /// 1, 2 or 4 bytes.
    size: u3,
    signed: bool,
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2) return null;
    return switch (instr.hw1 & encodings.mask) {
        encodings.str, encodings.strh, encodings.strb => store,
        encodings.ldr, encodings.ldrh, encodings.ldrb, encodings.ldrsb, encodings.ldrsh => load,
        else => null,
    };
}

/// The access an encoding this group claims makes on `cpu`'s registers.
pub fn access(cpu: *const Cpu, hw1: u16) Access {
    const kind = hw1 & encodings.mask;
    const size: u3 = switch (kind) {
        encodings.str, encodings.ldr => 4,
        encodings.strh, encodings.ldrh, encodings.ldrsh => 2,
        else => 1,
    };
    const rm: u4 = @intCast((hw1 >> 6) & 7);
    const rn: u4 = @intCast((hw1 >> 3) & 7);
    return .{
        .rt = @intCast(hw1 & 7),
        .address = cpu.regs.get(rn) +% cpu.regs.get(rm),
        .size = size,
        .signed = kind == encodings.ldrsb or kind == encodings.ldrsh,
    };
}

fn store(cpu: *Cpu, instr: Instr) op.Error!void {
    const a = access(cpu, instr.hw1);
    try alignment.memU(cpu.bus, a.address, a.size);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, cpu.regs.get(a.rt), .little);
    try cpu.bus.write(a.address, bytes[0..a.size]);
}

fn load(cpu: *Cpu, instr: Instr) op.Error!void {
    const a = access(cpu, instr.hw1);
    try alignment.memU(cpu.bus, a.address, a.size);
    var bytes = @as([4]u8, @splat(0));
    try cpu.bus.read(a.address, bytes[0..a.size]);
    var value = std.mem.readInt(u32, &bytes, .little);
    if (a.signed) {
        const top: u5 = @intCast(@as(u6, a.size) * 8 - 1);
        if ((value >> top) & 1 != 0) value |= ~@as(u32, 0) << top;
    }
    cpu.regs.set(a.rt, value);
}

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const ldst_reg = @This();

/// 64 bytes of RAM at 0x2000_0000.
const Ram = struct {
    const base: u32 = 0x2000_0000;
    bytes: [64]u8 = @splat(0),

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn slot(self: *Ram, address: u32, len: usize) test_bus.Error![]u8 {
        if (address < base or address - base + len > self.bytes.len) return test_bus.Error.Unmapped;
        return self.bytes[address - base ..][0..len];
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
    const exec = ldst_reg.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "str and ldr [Rn, Rm] add the two registers" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base + 4;
    cpu.regs.low[2] = 8;
    cpu.regs.low[3] = 0x1234_5678;
    try run(&cpu, 0x508B); // str r3, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, ram.bytes[12..16], .little));
    try run(&cpu, 0x588C); // ldr r4, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs.low[4]);
}

test "byte and halfword stores write only their width" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 1;
    cpu.regs.low[3] = 0xAABB_CCDD;
    try run(&cpu, 0x548B); // strb r3, [r1, r2]
    cpu.regs.low[2] = 2;
    try run(&cpu, 0x528B); // strh r3, [r1, r2]
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xDD, 0xDD, 0xCC, 0x00 }, ram.bytes[0..5]);
}

test "ldrb and ldrh zero-extend, ldrsb and ldrsh sign-extend" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    ram.bytes[0] = 0x81;
    ram.bytes[2] = 0x34;
    ram.bytes[3] = 0x92;
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 0;
    try run(&cpu, 0x5C8B); // ldrb r3, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0x81), cpu.regs.low[3]);
    try run(&cpu, 0x568B); // ldrsb r3, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF81), cpu.regs.low[3]);
    cpu.regs.low[2] = 2;
    try run(&cpu, 0x5A8B); // ldrh r3, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0x9234), cpu.regs.low[3]);
    try run(&cpu, 0x5E8B); // ldrsh r3, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0xFFFF_9234), cpu.regs.low[3]);
}

test "a positive halfword stays positive under ldrsh" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    ram.bytes[0] = 0xFF;
    ram.bytes[1] = 0x7F;
    cpu.regs.low[1] = Ram.base;
    try run(&cpu, 0x5E8B); // ldrsh r3, [r1, r2]
    try std.testing.expectEqual(@as(u32, 0x7FFF), cpu.regs.low[3]);
}

test "the group leaves the immediate-offset and wide space alone" {
    const imm: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = 0x6000, .size = 2 };
    try std.testing.expect(ldst_reg.group.decode(imm) == null);
    const t_wide: chip_root.core.cpu.instr.Instr = .{ .address = 0, .hw1 = 0x5000, .hw2 = 0, .size = 4 };
    try std.testing.expect(ldst_reg.group.decode(t_wide) == null);
}
