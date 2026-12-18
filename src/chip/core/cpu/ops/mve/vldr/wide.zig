//! MVE widening loads and narrowing stores (RA8EMU-25): VLDRB.S16/U16/
//! S32/U32, VLDRH.S32/U32, VSTRB.16/32 and VSTRH.32. contiguous.zig plans
//! the addresses by the memory size and converts each element; this file
//! moves the active ones through the bus, lowest first, then advances VPT
//! and writes Rn back once every access is done.
//!
//!   hw1 111U 110P AD0W LHRn    hw2 Qd 0 111 size imm7
//!
//! H picks halfwords in memory (else bytes) and size the register element
//! (01 half, 10 word). Rn and Qd are three bits, so neither PC, SP nor Q8+
//! can be named. H with a halfword element, sizes 00 and 11, P and W both
//! clear (other encodings) and a store with U set stay unclaimed.
//! Active elements are MemA accesses and fault before reaching the bus.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const contiguous = mve.contiguous;
const Size = mve.qreg.Size;

pub const group: op.Group = .{ .name = "mve_vldr_wide", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xEE40;
    pub const hw1: u16 = 0xEC00;
    pub const hw2_mask: u16 = 0x1E00;
    pub const hw2: u16 = 0x0E00;
};

pub const Sizes = struct { memory: Size, element: Size };

/// The memory and register element sizes, or null for other encodings.
pub fn sizesOf(instr: Instr) ?Sizes {
    const half = instr.hw1 >> 3 & 1 == 1;
    return switch (instr.hw2 >> 7 & 3) {
        1 => if (half) null else .{ .memory = .byte, .element = .half },
        2 => .{ .memory = if (half) .half else .byte, .element = .word },
        else => null,
    };
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    _ = sizesOf(instr) orelse return null;
    const pre = instr.hw1 >> 8 & 1 == 1;
    const wback = instr.hw1 >> 5 & 1 == 1;
    const is_load = instr.hw1 >> 4 & 1 == 1;
    const unsigned = instr.hw1 >> 12 & 1 == 1;
    if (!pre and !wback) return null;
    if (!is_load and unsigned) return null;
    return &run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const rn: u4 = @intCast(instr.hw1 & 7);
    const s = sizesOf(instr).?;
    const p = contiguous.plan(.{
        .base = cpu.regs.get(rn),
        .imm7 = @truncate(instr.hw2),
        .size = s.memory,
        .add = instr.hw1 >> 7 & 1 == 1,
        .pre = instr.hw1 >> 8 & 1 == 1,
        .wback = instr.hw1 >> 5 & 1 == 1,
    });
    const qd: u3 = @intCast(instr.hw2 >> 13 & 7);
    const mask = mve_beats.mask(cpu);
    if (instr.hw1 >> 4 & 1 == 1) {
        const signed = instr.hw1 >> 12 & 1 == 0;
        mve_beats.keep(cpu, qd, try load(cpu, p.start, s, mask, signed));
    } else {
        try store(cpu, p.start, s, mask, mve.qreg.read(&cpu.fp.bank, qd));
    }
    mve_beats.finish(cpu);
    if (p.wback) |value| cpu.regs.set(rn, value);
}

fn load(cpu: *Cpu, start: u32, s: Sizes, mask: u16, signed: bool) op.Error!u128 {
    var out: u128 = 0;
    for (0..mve.qreg.lanes(s.element)) |k| {
        const e: u8 = @intCast(k);
        if (!mve.predicate.active(mask, s.element, e)) continue;
        try alignment.memA(contiguous.address(start, s.memory, e), contiguous.bytes(s.memory));
        var buf: [4]u8 = .{ 0, 0, 0, 0 };
        try cpu.bus.read(contiguous.address(start, s.memory, e), buf[0..contiguous.bytes(s.memory)]);
        const raw = std.mem.readInt(u32, &buf, .little);
        const value = contiguous.element(.{ .value = raw, .msize = s.memory, .signed = signed, .store = false });
        out = mve.qreg.setElem(out, s.element, e, value);
    }
    return out;
}

fn store(cpu: *Cpu, start: u32, s: Sizes, mask: u16, value: u128) op.Error!void {
    for (0..mve.qreg.lanes(s.element)) |k| {
        const e: u8 = @intCast(k);
        if (!mve.predicate.active(mask, s.element, e)) continue;
        try alignment.memA(contiguous.address(start, s.memory, e), contiguous.bytes(s.memory));
        const raw = mve.qreg.elem(value, s.element, e);
        var buf: [4]u8 = undefined;
        std.mem.writeInt(
            u32,
            &buf,
            contiguous.element(.{ .value = raw, .msize = s.memory, .signed = false, .store = true }),
            .little,
        );
        try cpu.bus.write(contiguous.address(start, s.memory, e), buf[0..contiguous.bytes(s.memory)]);
    }
}

const test_bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const vldr = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const vpt = chip_root.core.cpu.mve.vpt;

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

const ram_base = Ram.base;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn counting() Ram {
    var ram: Ram = .{};
    for (&ram.bytes, 0..) |*b, i| {
        b.* = @intCast(i);
    }
    return ram;
}

fn step(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = vldr.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn bytesAt(ram: *Ram, offset: usize) u128 {
    return std.mem.readInt(u128, ram.bytes[offset..][0..16], .little);
}

test "vldrb.s16 q0, [r1, #3] sign-extends eight bytes" {
    var ram = counting();
    ram.bytes[4] = 0x80;
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    try step(&cpu, 0xED91, 0x0E83);
    const q = test_qreg.read(&cpu.fp.bank, 0);
    try std.testing.expectEqual(@as(u32, 0x0003), test_qreg.elem(q, .half, 0));
    try std.testing.expectEqual(@as(u32, 0xFF80), test_qreg.elem(q, .half, 1));
    try std.testing.expectEqual(@as(u32, 0x000A), test_qreg.elem(q, .half, 7));
}

test "vldrb.u16 q1, [r2, #-2]! zero-extends and writes Rn back" {
    var ram = counting();
    ram.bytes[0x0E] = 0xF0;
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(2, ram_base + 0x10);
    try step(&cpu, 0xFD32, 0x2E82);
    try std.testing.expectEqual(@as(u32, 0x00F0), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 1), .half, 0));
    try std.testing.expectEqual(ram_base + 0x0E, cpu.regs.get(2));
}

test "vldrb.s32 q2, [r3], #4 post-indexes by bytes" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(3, ram_base);
    try step(&cpu, 0xECB3, 0x4F04);
    try std.testing.expectEqual(@as(u128, 0x00000003_00000002_00000001_00000000), test_qreg.read(&cpu.fp.bank, 2));
    try std.testing.expectEqual(ram_base + 4, cpu.regs.get(3));
}

test "vldrh.s32 q4, [r1, #4] sign-extends halfwords" {
    var ram = counting();
    ram.bytes[7] = 0x80;
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    try step(&cpu, 0xED99, 0x8F02);
    const q = test_qreg.read(&cpu.fp.bank, 4);
    try std.testing.expectEqual(@as(u32, 0x0504), test_qreg.elem(q, .word, 0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_8006), test_qreg.elem(q, .word, 1));
}

test "halfword memory elements fault when the base is misaligned" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base + 1);
    try std.testing.expectError(error.Unaligned, step(&cpu, 0xED99, 0x8F02));
}

test "vstrb.32 q1, [r1, #-1]! keeps each word's low byte" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(&cpu.fp.bank, 1, 0xAAAAAA44_BBBBBB33_CCCCCC22_DDDDDD11);
    cpu.regs.set(1, ram_base + 9);
    try step(&cpu, 0xED21, 0x2F01);
    try std.testing.expectEqual(@as(u128, 0x44332211), bytesAt(&ram, 8));
    try std.testing.expectEqual(ram_base + 8, cpu.regs.get(1));
}

test "vstrh.32 q2, [r1], #2 under a predicate skips inactive words" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(&cpu.fp.bank, 2, 0x00004444_00003333_00002222_00001111);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x0F0F }, 0b1000);
    cpu.regs.set(1, ram_base);
    try step(&cpu, 0xECA9, 0x4F01);
    try std.testing.expectEqual(@as(u128, 0x0000_3333_0000_1111), bytesAt(&ram, 0));
    try std.testing.expectEqual(ram_base + 2, cpu.regs.get(1));
}

test "unclaimed: H with half elements, size 0 and 3, P and W clear, VSTR with U" {
    try std.testing.expect(vldr.group.decode(wide(0xED99, 0x0E82)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xED91, 0x0E03)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xED91, 0x0F83)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xEC91, 0x0E83)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFD81, 0x0E81)) == null);
}
