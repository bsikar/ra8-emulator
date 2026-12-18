//! Load and store with an immediate offset, 16-bit: STR/LDR, STRB/LDRB and
//! STRH/LDRH [Rn, #imm5] (T1), and STR/LDR [SP, #imm8] (T2). No writeback,
//! and byte and halfword loads zero-extend. An unaligned word or halfword
//! goes through as bytes, the behaviour with CCR.UNALIGN_TRP clear; with it
//! set the core stops (RA8EMU-85).
const std = @import("std");

const alignment = @import("../../alignment.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xF800;
    pub const str_imm5: u16 = 0x6000;
    pub const ldr_imm5: u16 = 0x6800;
    pub const strb_imm5: u16 = 0x7000;
    pub const ldrb_imm5: u16 = 0x7800;
    pub const strh_imm5: u16 = 0x8000;
    pub const ldrh_imm5: u16 = 0x8800;
    pub const str_sp: u16 = 0x9000;
    pub const ldr_sp: u16 = 0x9800;
};

pub const group: op.Group = .{ .name = "ldst_imm", .decode = decode };

/// What one encoding moves and where.
pub const Access = struct {
    rt: u4,
    address: u32,
    /// 1, 2 or 4 bytes.
    size: u3,
    load: bool,
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 2) return null;
    return switch (instr.hw1 & encodings.mask) {
        encodings.str_imm5, encodings.strb_imm5, encodings.strh_imm5, encodings.str_sp => store,
        encodings.ldr_imm5, encodings.ldrb_imm5, encodings.ldrh_imm5, encodings.ldr_sp => load,
        else => null,
    };
}

/// The access an encoding this group claims makes on `cpu`'s registers.
pub fn access(cpu: *const Cpu, hw1: u16) Access {
    const kind = hw1 & encodings.mask;
    const is_load = kind & 0x0800 != 0;
    if (kind & ~@as(u16, 0x0800) == encodings.str_sp) {
        const offset = @as(u32, hw1 & 0xFF) << 2;
        return .{ .rt = @intCast((hw1 >> 8) & 7), .address = cpu.regs.sp() +% offset, .size = 4, .load = is_load };
    }
    const size: u3 = switch (kind & ~@as(u16, 0x0800)) {
        encodings.str_imm5 => 4,
        encodings.strb_imm5 => 1,
        else => 2,
    };
    const offset = @as(u32, (hw1 >> 6) & 0x1F) * size;
    const rn: u4 = @intCast((hw1 >> 3) & 7);
    return .{ .rt = @intCast(hw1 & 7), .address = cpu.regs.get(rn) +% offset, .size = size, .load = is_load };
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
    cpu.regs.set(a.rt, std.mem.readInt(u32, &bytes, .little));
}

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const ldst_imm = @This();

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
    const exec = ldst_imm.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "str r3, [r7, #12] and ldr back scale imm5 by four" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[7] = Ram.base + 8;
    cpu.regs.low[3] = 0xCAFE_F00D;
    try run(&cpu, 0x60FB);
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), std.mem.readInt(u32, ram.bytes[20..24], .little));
    try run(&cpu, 0x68F8); // ldr r0, [r7, #12]
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), cpu.regs.low[0]);
}

test "byte and halfword stores write only their width and loads zero-extend" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[1] = Ram.base;
    cpu.regs.low[2] = 0xFFFF_FF81;
    try run(&cpu, 0x704A); // strb r2, [r1, #1]
    try run(&cpu, 0x804A); // strh r2, [r1, #2]
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x81, 0x81, 0xFF, 0x00 }, ram.bytes[0..5]);
    try run(&cpu, 0x784B); // ldrb r3, [r1, #1]
    try std.testing.expectEqual(@as(u32, 0x81), cpu.regs.low[3]);
    try run(&cpu, 0x884C); // ldrh r4, [r1, #2]
    try std.testing.expectEqual(@as(u32, 0xFF81), cpu.regs.low[4]);
}

test "sp-relative str and ldr use the selected stack and scale imm8" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.control = test_regs.control_bits.spsel;
    cpu.regs.psp = Ram.base + 16;
    cpu.regs.low[5] = 0x1234_5678;
    try run(&cpu, 0x9502); // str r5, [sp, #8]
    try std.testing.expectEqual(@as(u32, 0x1234_5678), std.mem.readInt(u32, ram.bytes[24..28], .little));
    try run(&cpu, 0x9E02); // ldr r6, [sp, #8]
    try std.testing.expectEqual(@as(u32, 0x1234_5678), cpu.regs.low[6]);
}

test "a fault on load leaves Rt alone" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.low[0] = 0x1000_0000;
    cpu.regs.low[1] = 9;
    try std.testing.expectError(test_bus.Error.Unmapped, run(&cpu, 0x6801)); // ldr r1, [r0]
    try std.testing.expectEqual(@as(u32, 9), cpu.regs.low[1]);
}

test "neighbouring encodings are not claimed" {
    // 5800 ldr reg, 4800 ldr literal, a800 add rd sp, b580 push, 5000 str reg
    for ([_]u16{ 0x5800, 0x4800, 0xA800, 0xB580, 0x5000 }) |hw1| {
        try std.testing.expect(ldst_imm.group.decode(.{ .address = 0, .hw1 = hw1, .size = 2 }) == null);
    }
}
