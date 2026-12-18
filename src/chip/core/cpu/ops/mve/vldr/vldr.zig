//! MVE contiguous VLDR/VSTR with elements as wide as memory (RA8EMU-25):
//! VLDRB.8, VLDRH.16, VLDRW.32 and their stores. contiguous.zig plans the
//! addresses; this file moves the active elements through the bus, lowest
//! first, then advances VPT and writes Rn back once every access is done.
//!
//!   hw1 1110 110 P A D W L Rn    hw2 Qd 1 111 size imm7
//!
//! A adds the offset, L loads. P and W both clear is another encoding,
//! and D set (Q8 and up), size 11, a PC base, or an SP base with writeback
//! stay unclaimed (CONSTRAINED UNPREDICTABLE, undefined as QEMU does).
//! Active elements are MemA accesses and fault before reaching the bus.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

pub const wide = @import("wide.zig");

const contiguous = mve.contiguous;
const Size = mve.qreg.Size;

pub const group: op.Group = .{ .name = "mve_vldr", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xFE40;
    pub const hw1: u16 = 0xEC00;
    pub const hw2_mask: u16 = 0x1E00;
    pub const hw2: u16 = 0x1E00;
};

pub fn sizeOf(instr: Instr) ?Size {
    return switch (instr.hw2 >> 7 & 3) {
        0 => .byte,
        1 => .half,
        2 => .word,
        else => null,
    };
}

/// The address plan for `base`, Rn's value.
pub fn form(instr: Instr, base: u32) ?contiguous.Form {
    return .{
        .base = base,
        .imm7 = @truncate(instr.hw2),
        .size = sizeOf(instr) orelse return null,
        .add = instr.hw1 >> 7 & 1 == 1,
        .pre = instr.hw1 >> 8 & 1 == 1,
        .wback = instr.hw1 >> 5 & 1 == 1,
    };
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const f = form(instr, 0) orelse return null;
    const rn = instr.hw1 & 0xF;
    if (!f.pre and !f.wback) return null;
    if (rn == 15 or (rn == 13 and f.wback)) return null;
    return &run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const f = form(instr, cpu.regs.get(rn)).?;
    const p = contiguous.plan(f);
    const qd: u3 = @intCast(instr.hw2 >> 13);
    const mask = mve_beats.mask(cpu);
    if (instr.hw1 >> 4 & 1 == 1) {
        mve_beats.keep(cpu, qd, try load(cpu, p.start, f.size, mask));
    } else {
        try store(cpu, p.start, f.size, mask, mve.qreg.read(&cpu.fp.bank, qd));
    }
    mve_beats.finish(cpu);
    if (p.wback) |value| cpu.regs.set(rn, value);
}

fn load(cpu: *Cpu, start: u32, size: Size, mask: u16) op.Error!u128 {
    var out: u128 = 0;
    for (0..mve.qreg.lanes(size)) |k| {
        const e: u8 = @intCast(k);
        if (!mve.predicate.active(mask, size, e)) continue;
        try alignment.memA(contiguous.address(start, size, e), contiguous.bytes(size));
        var buf: [4]u8 = .{ 0, 0, 0, 0 };
        try cpu.bus.read(contiguous.address(start, size, e), buf[0..contiguous.bytes(size)]);
        out = mve.qreg.setElem(out, size, e, std.mem.readInt(u32, &buf, .little));
    }
    return out;
}

fn store(cpu: *Cpu, start: u32, size: Size, mask: u16, value: u128) op.Error!void {
    for (0..mve.qreg.lanes(size)) |k| {
        const e: u8 = @intCast(k);
        if (!mve.predicate.active(mask, size, e)) continue;
        try alignment.memA(contiguous.address(start, size, e), contiguous.bytes(size));
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, mve.qreg.elem(value, size, e), .little);
        try cpu.bus.write(contiguous.address(start, size, e), buf[0..contiguous.bytes(size)]);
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

fn test_wide(hw1: u16, hw2: u16) test_Instr {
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
    const instr = test_wide(hw1, hw2);
    const exec = vldr.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn bytesAt(ram: *Ram, offset: usize) u128 {
    return std.mem.readInt(u128, ram.bytes[offset..][0..16], .little);
}

test "vldrb.u8 q0, [r1, #3] loads sixteen bytes from the offset" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    try step(&cpu, 0xED91, 0x1E03);
    try std.testing.expectEqual(bytesAt(&ram, 3), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(ram_base, cpu.regs.get(1));
}

test "vldrh.u16 q2, [r1, #-4]! pre-indexes and writes Rn back" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base + 0x10);
    try step(&cpu, 0xED31, 0x5E82);
    try std.testing.expectEqual(bytesAt(&ram, 0x0C), test_qreg.read(&cpu.fp.bank, 2));
    try std.testing.expectEqual(ram_base + 0x0C, cpu.regs.get(1));
}

test "vldrw.u32 q7, [r1], #8 post-indexes" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    try step(&cpu, 0xECB1, 0xFF02);
    try std.testing.expectEqual(bytesAt(&ram, 0), test_qreg.read(&cpu.fp.bank, 7));
    try std.testing.expectEqual(ram_base + 8, cpu.regs.get(1));
}

test "vstrw.32 q0, [r1, #-8]! stores and writes Rn back" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(&cpu.fp.bank, 0, 0x44444444_33333333_22222222_11111111);
    cpu.regs.set(1, ram_base + 0x20);
    try step(&cpu, 0xED21, 0x1F02);
    try std.testing.expectEqual(@as(u128, 0x44444444_33333333_22222222_11111111), bytesAt(&ram, 0x18));
    try std.testing.expectEqual(ram_base + 0x18, cpu.regs.get(1));
}

test "a predicated load zeroes inactive lanes and never reads them" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(&cpu.fp.bank, 0, ~@as(u128, 0));
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x000F }, 0b1000);
    cpu.regs.set(1, ram_base + 0x38);
    try step(&cpu, 0xED91, 0x1F01);
    try std.testing.expectEqual(@as(u128, 0x3F3E3D3C), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u4, 0), cpu.fp.vpr.mask01);
}

test "a predicated store leaves inactive lanes' memory alone" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(&cpu.fp.bank, 1, 0x7777_6666_5555_4444_3333_2222_1111_0000);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x000C }, 0b1000);
    cpu.regs.set(1, ram_base);
    try step(&cpu, 0xED81, 0x3E81);
    try std.testing.expectEqual(@as(u128, 0x1111_0000_0000), bytesAt(&ram, 0));
}

test "a faulting load leaves Rn unwritten" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base + 0x38);
    try std.testing.expectError(test_bus.Error.Unmapped, step(&cpu, 0xECB1, 0xFF02));
    try std.testing.expectEqual(ram_base + 0x38, cpu.regs.get(1));
}

test "word elements fault when the contiguous base is not word aligned" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base + 2);
    try std.testing.expectError(error.Unaligned, step(&cpu, 0xECB1, 0xFF02));
}

test "an SP ram_base without writeback is claimed" {
    try std.testing.expect(vldr.group.decode(test_wide(0xED9D, 0x1F01)) != null);
}

test "unclaimed: PC ram_base, SP with writeback, P and W clear, Q8+, size 3" {
    try std.testing.expect(vldr.group.decode(test_wide(0xED9F, 0x1E03)) == null);
    try std.testing.expect(vldr.group.decode(test_wide(0xED3D, 0x1E01)) == null);
    try std.testing.expect(vldr.group.decode(test_wide(0xEC91, 0x1E01)) == null);
    try std.testing.expect(vldr.group.decode(test_wide(0xEDD1, 0x1E03)) == null);
    try std.testing.expect(vldr.group.decode(test_wide(0xED91, 0x1F83)) == null);
}
