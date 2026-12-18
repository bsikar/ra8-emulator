//! MVE 64-bit gather loads and scatter stores with vector offsets
//! (RA8EMU-25): VLDRD.U64 and VSTRD.64 [Rn, Qm{, uxtw #3}]. Each
//! doubleword moves as two word beats, each under its own beat's
//! predicate; the even word of its Qm pair holds the offset for both.
//! Inactive beats load as zero and touch no memory, then VPT advances.
//!
//!   hw1 111U 1100 1D0L Rn      hw2 Qd 0 111 11 1 M 1 Qm os
//!
//! A load needs U set (there is no signed 64-bit form) and a store U
//! clear. Q8+ (D or M), Rn = PC and a load whose Qd is Qm stay unclaimed.
//! The narrower element sizes live in mve_gather.zig.
const std = @import("std");

const alignment = @import("../../alignment.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_beats = @import("beats.zig");
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const gather = mve.gather;

pub const group: op.Group = .{ .name = "mve_gather64", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xEFE0;
    pub const hw1: u16 = 0xEC80;
    pub const hw2_mask: u16 = 0x1FF0;
    pub const hw2: u16 = 0x0FD0;
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    if (instr.hw1 & 0xF == 15) return null;
    const load = instr.hw1 >> 4 & 1 == 1;
    const unsigned = instr.hw1 >> 12 & 1 == 1;
    if (load != unsigned) return null;
    if (load and instr.hw2 >> 13 & 7 == instr.hw2 >> 1 & 7) return null;
    return &run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const base = cpu.regs.get(@intCast(instr.hw1 & 0xF));
    const qd: u3 = @intCast(instr.hw2 >> 13 & 7);
    const offsets = mve.qreg.read(&cpu.fp.bank, @intCast(instr.hw2 >> 1 & 7));
    const load = instr.hw1 >> 4 & 1 == 1;
    const mask = mve_beats.mask(cpu);
    const value = mve.qreg.read(&cpu.fp.bank, qd);
    var out: u128 = 0;
    for (0..4) |k| {
        const e: u8 = @intCast(k);
        if (!mve.predicate.active(mask, .word, e)) continue;
        const at = gather.beatAddress(.{
            .base = base,
            .offset = mve.qreg.elem(offsets, .word, e & 0b10),
            .os = instr.hw2 & 1 == 1,
            .odd = e & 1 == 1,
        });
        try alignment.memA(at, 4);
        var buf: [4]u8 = undefined;
        if (load) {
            try cpu.bus.read(at, &buf);
            out = mve.qreg.setElem(out, .word, e, std.mem.readInt(u32, &buf, .little));
        } else {
            std.mem.writeInt(u32, &buf, mve.qreg.elem(value, .word, e), .little);
            try cpu.bus.write(at, &buf);
        }
    }
    if (load) mve_beats.keep(cpu, qd, out);
    mve_beats.finish(cpu);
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

test "vldrd.u64 q0, [r1, q1] gathers two doublewords" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 1, 0xFFFFFFFF_00000008_FFFFFFFF_00000020);
    try step(&cpu, 0xFC91, 0x0FD2);
    try std.testing.expectEqual(@as(u128, 0x0F0E0D0C_0B0A0908_27262524_23222120), test_qreg.read(&cpu.fp.bank, 0));
}

test "doubleword gather faults when a word beat is misaligned" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base + 2);
    try std.testing.expectError(error.Unaligned, step(&cpu, 0xFC91, 0x0FD2));
}

test "vldrd.u64 q2, [r1, q3, uxtw #3] under a predicate zeroes the inactive beat" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 3, 0x00000000_00000001_00000000_00000002);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x0FFF }, 0b1000);
    try step(&cpu, 0xFC91, 0x4FD7);
    try std.testing.expectEqual(@as(u128, 0x00000000_0B0A0908_17161514_13121110), test_qreg.read(&cpu.fp.bank, 2));
}

test "vstrd.64 q4, [sp, q5, uxtw #3] scatters doublewords off SP" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(13, ram_base);
    test_qreg.write(&cpu.fp.bank, 4, 0x44444444_33333333_22222222_11111111);
    test_qreg.write(&cpu.fp.bank, 5, 0x00000000_00000000_00000000_00000001);
    try step(&cpu, 0xEC8D, 0x8FDB);
    try std.testing.expectEqual(@as(u128, 0x44444444_33333333), bytesAt(&ram, 0) & 0xFFFFFFFF_FFFFFFFF);
    try std.testing.expectEqual(@as(u64, 0x22222222_11111111), std.mem.readInt(u64, ram.bytes[8..16], .little));
}

test "unclaimed: signed load, store with U, Qd is Qm, Rn PC, Q8+" {
    try std.testing.expect(vldr.group.decode(wide(0xEC91, 0x0FD2)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC81, 0x0FD2)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x2FD2)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC9F, 0x0FD2)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFCD1, 0x0FD2)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x0FF2)) == null);
}
