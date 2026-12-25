//! MVE vector-base gather loads and scatter stores (RA8EMU-25):
//! VLDRW.U32, VLDRD.U64, VSTRW.32 and VSTRD.64 [Qm, #imm]{!}. Each Qm
//! word (or the even word of each doubleword pair) is a base address that
//! gather.vectorAddress moves by imm7; a doubleword's odd beat sits four
//! bytes higher. Active beats go through the bus lowest first, inactive
//! ones load as zero and touch no memory. With writeback every address,
//! predicated or not, replaces its Qm element, then VPT advances.
//!
//!   hw1 1111 1101 A D W L Qm[2:0] 0    hw2 Qd 1 111 D M imm7
//!
//! hw2 bit 8 picks doublewords. Q8+ (D or M) and a load whose Qd is Qm
//! stay unclaimed.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const gather = mve.gather;

pub const group: op.Group = .{ .name = "mve_gather_imm", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xFF01;
    pub const hw1: u16 = 0xFD00;
    pub const hw2_mask: u16 = 0x1E00;
    pub const hw2: u16 = 0x1E00;
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    if (instr.hw1 >> 6 & 1 == 1 or instr.hw2 >> 7 & 1 == 1) return null;
    const load = instr.hw1 >> 4 & 1 == 1;
    if (load and instr.hw2 >> 13 & 7 == instr.hw1 >> 1 & 7) return null;
    return &run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const qm: u3 = @intCast(instr.hw1 >> 1 & 7);
    const qd: u3 = @intCast(instr.hw2 >> 13 & 7);
    const double = instr.hw2 >> 8 & 1 == 1;
    const load = instr.hw1 >> 4 & 1 == 1;
    const bases = mve.qreg.read(&cpu.fp.bank, qm);
    const value = mve.qreg.read(&cpu.fp.bank, qd);
    const mask = mve_beats.mask(cpu);
    var out: u128 = 0;
    var moved = bases;
    for (0..4) |k| {
        const e: u8 = @intCast(k);
        const slot: u8 = if (double) e & 0b10 else e;
        const at = gather.vectorAddress(.{
            .element = mve.qreg.elem(bases, .word, slot),
            .imm7 = @truncate(instr.hw2),
            .add = instr.hw1 >> 7 & 1 == 1,
            .double = double,
        });
        if (!double or e & 1 == 1) moved = mve.qreg.setElem(moved, .word, slot, at);
        const beat = if (double and e & 1 == 1) at +% 4 else at;
        if (!mve.predicate.active(mask, .word, e)) continue;
        try alignment.memA(beat, 4);
        var buf: [4]u8 = undefined;
        if (load) {
            try cpu.bus.read(beat, &buf);
            out = mve.qreg.setElem(out, .word, e, std.mem.readInt(u32, &buf, .little));
        } else {
            std.mem.writeInt(u32, &buf, mve.qreg.elem(value, .word, e), .little);
            try cpu.bus.write(beat, &buf);
        }
    }
    if (load) mve_beats.keep(cpu, qd, out);
    if (instr.hw1 >> 5 & 1 == 1) writeBack(cpu, qm, bases, moved, double);
    mve_beats.finish(cpu);
}

fn writeBack(cpu: *Cpu, qm: u3, bases: u128, moved: u128, double: bool) void {
    if (!double) return mve_beats.keep(cpu, qm, moved);
    const p = mve_beats.pending(cpu);
    var wb_mask: u16 = 0;
    if (p & 0x00F0 != 0) wb_mask |= 0x000F;
    if (p & 0xF000 != 0) wb_mask |= 0x0F00;
    mve.qreg.write(&cpu.fp.bank, qm, mve.predicate.merge(bases, moved, wb_mask));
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

const test_at = ram_base;

test "vldrw.u32 q0, [q1, #8] gathers words from four bases" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(
        &cpu.fp.bank,
        1,
        (@as(u128, test_at) << 96) | (@as(u128, test_at + 4) << 64) | (@as(u128, test_at +
            0x10) << 32) | (test_at + 0x28),
    );
    try step(&cpu, 0xFD92, 0x1E02);
    try std.testing.expectEqual(@as(u128, 0x0B0A0908_0F0E0D0C_1B1A1918_33323130), test_qreg.read(&cpu.fp.bank, 0));
}

test "vldrw.u32 q2, [q3, #-4]! writes every address back, inactive lanes too" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(
        &cpu.fp.bank,
        3,
        (@as(u128, test_at + 0x10) << 96) | (@as(u128, test_at + 0x0C) << 64) | (@as(u128, test_at +
            0x08) << 32) | (test_at + 0x04),
    );
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x00FF }, 0b1000);
    try step(&cpu, 0xFD36, 0x5E01);
    try std.testing.expectEqual(@as(u128, 0x07060504_03020100), test_qreg.read(&cpu.fp.bank, 2));
    try std.testing.expectEqual(
        (@as(u128, test_at + 0x0C) << 96) | (@as(u128, test_at + 0x08) << 64) | (@as(u128, test_at +
            0x04) << 32) | test_at,
        test_qreg.read(&cpu.fp.bank, 3),
    );
}

test "vldrd.u64 q4, [q5, #-8]! moves each doubleword and updates the even words" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(
        &cpu.fp.bank,
        5,
        (@as(u128, 0xAAAA_AAAA) << 96) | (@as(u128, test_at +
            0x18) << 64) | (@as(u128, 0xBBBB_BBBB) << 32) | (test_at + 0x08),
    );
    try step(&cpu, 0xFD3A, 0x9F01);
    try std.testing.expectEqual(@as(u128, 0x17161514_13121110_07060504_03020100), test_qreg.read(&cpu.fp.bank, 4));
    try std.testing.expectEqual(
        (@as(u128, 0xAAAA_AAAA) << 96) | (@as(u128, test_at + 0x10) << 64) | (@as(u128, 0xBBBB_BBBB) << 32) | test_at,
        test_qreg.read(&cpu.fp.bank, 5),
    );
}

test "vstrw.32 q6, [q7, #12]! scatters words and writes the bases back" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(&cpu.fp.bank, 6, 0x44444444_33333333_22222222_11111111);
    test_qreg.write(
        &cpu.fp.bank,
        7,
        (@as(u128, test_at + 0x08) << 96) | (@as(u128, test_at + 0x04) << 64) | (@as(u128, test_at +
            0x00) << 32) | (test_at + 0x0C),
    );
    try step(&cpu, 0xFDAE, 0xDE03);
    try std.testing.expectEqual(@as(u128, 0x11111111_44444444_33333333_22222222), bytesAt(&ram, 0x0C));
    try std.testing.expectEqual(@as(u32, test_at + 0x18), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 7), .word, 0));
}

test "vstrd.64 q0, [q1, #-16] scatters doublewords without writeback" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    test_qreg.write(&cpu.fp.bank, 0, 0x44444444_33333333_22222222_11111111);
    const bases = (@as(u128, test_at + 0x10) << 64) | (test_at + 0x30);
    test_qreg.write(&cpu.fp.bank, 1, bases);
    try step(&cpu, 0xFD02, 0x1F02);
    try std.testing.expectEqual(@as(u64, 0x44444444_33333333), std.mem.readInt(u64, ram.bytes[0..8], .little));
    try std.testing.expectEqual(@as(u64, 0x22222222_11111111), std.mem.readInt(u64, ram.bytes[0x20..0x28], .little));
    try std.testing.expectEqual(bases, test_qreg.read(&cpu.fp.bank, 1));
}

test "unclaimed: a load with Qd equal to Qm, Q8+, bit 16 set" {
    try std.testing.expect(vldr.group.decode(wide(0xFD90, 0x1E02)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFDD2, 0x1E02)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFD92, 0x1E82)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFD93, 0x1E02)) == null);
}

test "VLDRD.U64 writeback updates Qm slot 0 when resumed with ECI a0" {
    var ram: Ram = .{};
    for (0..ram.bytes.len) |i| {
        ram.bytes[i] = @intCast(i);
    }
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.xpsr = chip_root.core.cpu.it_state.put(cpu.regs.xpsr, 0x10);
    test_qreg.write(&cpu.fp.bank, 5, (@as(u128, test_at + 0x18) << 64) | (test_at + 0x08));
    try step(&cpu, 0xFD3A, 0x9F01); // vldrd.u64 q4, [q5, #-8]!
    try std.testing.expectEqual(@as(u32, test_at), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 5), .word, 0));
    try std.testing.expectEqual(@as(u32, test_at + 0x10), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 5), .word, 2));
}
