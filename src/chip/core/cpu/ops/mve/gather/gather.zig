//! MVE gather loads and scatter stores with vector offsets (RA8EMU-25):
//! VLDRB/VLDRH/VLDRW [Rn, Qm{, uxtw #n}] and VSTRB/VSTRH/VSTRW [Rn, Qm].
//! gather.zig works out each element's address; contiguous.element
//! widens or narrows it. Active elements go through the bus lowest first,
//! inactive ones load as zero and touch no memory, then VPT advances.
//!
//!   hw1 111U 1100 1D0L Rn      hw2 Qd 0 111 size msize[1] M msize[0] Qm os
//!
//! U clear makes a load signed and must be clear for a store. Q8+ (D or
//! M), Rn = PC, a load whose Qd is Qm, memory or element size 11 (the
//! 64-bit VLDRD/VSTRD, in mve_gather64.zig) and the size combinations
//! gather.valid rejects stay unclaimed.
const std = @import("std");

const alignment = @import("../../../alignment.zig");
const Cpu = @import("../../../cpu.zig").Cpu;

const chip_root = @import("../../../../../root.zig");

pub const imm = @import("imm.zig");
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const gather = mve.gather;
const contiguous = mve.contiguous;
const Size = mve.qreg.Size;

pub const group: op.Group = .{ .name = "mve_gather", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xEFA0;
    pub const hw1: u16 = 0xEC80;
    pub const hw2_mask: u16 = 0x1E00;
    pub const hw2: u16 = 0x0E00;
};

fn sizeOf(field: u16) ?Size {
    return switch (field) {
        0 => .byte,
        1 => .half,
        2 => .word,
        else => null,
    };
}

/// The access an encoding names, or null when it is not a defined one.
pub fn formOf(instr: Instr) ?gather.Form {
    const store = instr.hw1 >> 4 & 1 == 0;
    const f: gather.Form = .{
        .msize = sizeOf((instr.hw2 >> 5 & 2) | (instr.hw2 >> 4 & 1)) orelse return null,
        .esize = sizeOf(instr.hw2 >> 7 & 3) orelse return null,
        .signed = !store and instr.hw1 >> 12 & 1 == 0,
        .store = store,
        .os = instr.hw2 & 1 == 1,
    };
    if (store and instr.hw1 >> 12 & 1 == 1) return null;
    return if (gather.valid(f)) f else null;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    if (instr.hw1 >> 6 & 1 == 1 or instr.hw2 >> 5 & 1 == 1) return null;
    if (instr.hw1 & 0xF == 15) return null;
    const f = formOf(instr) orelse return null;
    if (!f.store and instr.hw2 >> 13 & 7 == instr.hw2 >> 1 & 7) return null;
    return &run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = formOf(instr).?;
    const base = cpu.regs.get(@intCast(instr.hw1 & 0xF));
    const qd: u3 = @intCast(instr.hw2 >> 13 & 7);
    const offsets = mve.qreg.read(&cpu.fp.bank, @intCast(instr.hw2 >> 1 & 7));
    const mask = mve_beats.mask(cpu);
    const value = mve.qreg.read(&cpu.fp.bank, qd);
    var out: u128 = 0;
    for (0..mve.qreg.lanes(f.esize)) |k| {
        const e: u8 = @intCast(k);
        if (!mve.predicate.active(mask, f.esize, e)) continue;
        const offset = mve.qreg.elem(offsets, f.esize, e);
        const at = gather.address(.{ .base = base, .offset = offset, .msize = f.msize, .os = f.os });
        const len = contiguous.bytes(f.msize);
        try alignment.memA(at, len);
        var buf: [4]u8 = .{ 0, 0, 0, 0 };
        if (f.store) {
            const raw = mve.qreg.elem(value, f.esize, e);
            std.mem.writeInt(
                u32,
                &buf,
                contiguous.element(
                    .{ .value = raw, .msize = f.msize, .signed = false, .store = true },
                ),
                .little,
            );
            try cpu.bus.write(at, buf[0..len]);
        } else {
            try cpu.bus.read(at, buf[0..len]);
            const raw = std.mem.readInt(u32, &buf, .little);
            out = mve.qreg.setElem(
                out,
                f.esize,
                e,
                contiguous.element(
                    .{ .value = raw, .msize = f.msize, .signed = f.signed, .store = false },
                ),
            );
        }
    }
    if (!f.store) mve_beats.keep(cpu, qd, out);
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

test "vldrb.u8 q0, [r1, q1] gathers bytes by offset" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 1, 0x00010203_04050607_08090A0B_0C0D0E3F);
    try step(&cpu, 0xFC91, 0x0E02);
    try std.testing.expectEqual(@as(u128, 0x00010203_04050607_08090A0B_0C0D0E3F), test_qreg.read(&cpu.fp.bank, 0));
}

test "vldrb.s16 q0, [r1, q1] sign-extends each gathered byte" {
    var ram = counting();
    ram.bytes[0x20] = 0x90;
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 1, 0x0001_0002_0003_0004_0005_0006_0007_0020);
    try step(&cpu, 0xEC91, 0x0E82);
    const q = test_qreg.read(&cpu.fp.bank, 0);
    try std.testing.expectEqual(@as(u32, 0xFF90), test_qreg.elem(q, .half, 0));
    try std.testing.expectEqual(@as(u32, 0x0001), test_qreg.elem(q, .half, 7));
}

test "vldrh.u16 q2, [r1, q3, uxtw #1] scales offsets by two" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 3, 0x0000_0001_0002_0003_0004_0005_0006_0007);
    try step(&cpu, 0xFC91, 0x4E97);
    const q = test_qreg.read(&cpu.fp.bank, 2);
    try std.testing.expectEqual(@as(u32, 0x0F0E), test_qreg.elem(q, .half, 0));
    try std.testing.expectEqual(@as(u32, 0x0100), test_qreg.elem(q, .half, 7));
}

test "vldrw.u32 q0, [r1, q1, uxtw #2] under a predicate zeroes inactive words" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 1, 0x00000000_0000FFFF_00000001_00000002);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x00FF }, 0b1000);
    try step(&cpu, 0xFC91, 0x0F43);
    try std.testing.expectEqual(@as(u128, 0x00000000_00000000_07060504_0B0A0908), test_qreg.read(&cpu.fp.bank, 0));
}

test "vstrb.32 q0, [r1, q1] scatters each word's low byte" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 0, 0x111111DD_222222CC_333333BB_444444AA);
    test_qreg.write(&cpu.fp.bank, 1, 0x00000000_00000003_00000009_0000000F);
    try step(&cpu, 0xEC81, 0x0F02);
    try std.testing.expectEqual(@as(u8, 0xAA), ram.bytes[0x0F]);
    try std.testing.expectEqual(@as(u8, 0xBB), ram.bytes[0x09]);
    try std.testing.expectEqual(@as(u8, 0xCC), ram.bytes[0x03]);
    try std.testing.expectEqual(@as(u8, 0xDD), ram.bytes[0x00]);
}

test "vstrw.32 q6, [sp, q7] scatters words off SP" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(13, ram_base + 0x10);
    test_qreg.write(&cpu.fp.bank, 6, 0x44444444_33333333_22222222_11111111);
    test_qreg.write(&cpu.fp.bank, 7, 0x00000000_00000004_00000008_0000000C);
    try step(&cpu, 0xEC8D, 0xCF4E);
    try std.testing.expectEqual(@as(u128, 0x11111111_22222222_33333333_44444444), bytesAt(&ram, 0x10));
}

test "word gather faults when an active element address is misaligned" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 1, 2);
    try std.testing.expectError(error.Unaligned, step(&cpu, 0xFC91, 0x0F42));
}

test "unclaimed: Qd is Qm on a load, os with bytes, signed same width, Rn PC, Q8+, size 3" {
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x2E02)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x0E83)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xEC91, 0x4E96)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC9F, 0x0E02)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFCD1, 0x0E02)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x0E22)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x0FD2)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC81, 0x0E02)) == null);
}
