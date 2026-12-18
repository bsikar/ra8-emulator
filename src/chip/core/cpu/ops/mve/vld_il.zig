//! MVE interleaving loads and stores (RA8EMU-25): VLD20/VLD21,
//! VLD40..VLD43, VST20/VST21 and VST40..VST43 with {Qd..Qd+n-1}, [Rn]{!}.
//! interleave.zig gives each beat's word offset and the register and
//! element of every memory element in it. The four words move lowest
//! beat first; W adds 32 (VLD2/VST2) or 64 (VLD4/VST4) to Rn after.
//! These are not predicated and leave VPT alone, as QEMU models them;
//! beats EPSR.ECI marks done are skipped and ECI moves on after.
//!
//!   hw1 1111 1100 1 D W L Rn      hw2 Qd 1 111 size pat 0000 four
//!
//! Q8+ (D set), a register list past Q7, size 11, a pattern past the
//! list, Rn = PC and SP with writeback stay unclaimed.
const std = @import("std");

const alignment = @import("../../alignment.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_beats = @import("beats.zig");
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const interleave = mve.interleave;
const Size = mve.qreg.Size;

pub const group: op.Group = .{ .name = "mve_vld_il", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xFFC0;
    pub const hw1: u16 = 0xFC80;
    pub const hw2_mask: u16 = 0x1E1E;
    pub const hw2: u16 = 0x1E00;
};

fn regsOf(instr: Instr) u3 {
    return if (instr.hw2 & 1 == 1) 4 else 2;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const regs = regsOf(instr);
    const rn = instr.hw1 & 0xF;
    if (rn == 15 or (rn == 13 and instr.hw1 >> 5 & 1 == 1)) return null;
    if (instr.hw2 >> 7 & 3 == 3) return null;
    if (instr.hw2 >> 5 & 3 >= regs) return null;
    if ((instr.hw2 >> 13) + regs > 8) return null;
    return &run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const regs = regsOf(instr);
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const base = cpu.regs.get(rn);
    const qd: u3 = @intCast(instr.hw2 >> 13);
    const size: Size = @fromBackingInt(@intCast(instr.hw2 >> 7 & 3));
    const load = instr.hw1 >> 4 & 1 == 1;
    var q: [4]u128 = undefined;
    for (0..regs) |r| {
        q[r] = mve.qreg.read(&cpu.fp.bank, @intCast(qd + r));
    }
    const pending = mve_beats.pending(cpu);
    for (0..4) |b| {
        if (pending >> @intCast(b * 4) & 1 == 0) continue;
        const off = interleave.beatOffset(.{ .regs = regs, .pat = @intCast(instr.hw2 >> 5 & 3), .beat = @intCast(b) });
        try alignment.memA(base +% off, @intCast(mve.qreg.bits(size) / 8));
        var buf: [4]u8 = undefined;
        if (load) {
            try cpu.bus.read(base +% off, &buf);
            scatter(&q, regs, size, off, std.mem.readInt(u32, &buf, .little));
        } else {
            std.mem.writeInt(u32, &buf, collect(&q, regs, size, off), .little);
            try cpu.bus.write(base +% off, &buf);
        }
    }
    if (load) for (0..regs) |r| {
        mve.qreg.write(&cpu.fp.bank, @intCast(qd + r), q[r]);
    };
    if (instr.hw1 >> 5 & 1 == 1) cpu.regs.set(rn, base +% @as(u32, regs) * 16);
    mve_beats.finishEci(cpu);
}

/// Spreads one loaded word's elements over the registers.
fn scatter(q: *[4]u128, regs: u3, size: Size, off: u32, word: u32) void {
    const step = mve.qreg.bits(size) / 8;
    var k: u32 = 0;
    while (k < 4) : (k += step) {
        const s = interleave.slot(regs, size, off + k);
        const value = if (step == 4) word else (word >> @intCast(k * 8)) & ((@as(u32, 1) << @intCast(step * 8)) - 1);
        q[s.reg] = mve.qreg.setElem(q[s.reg], size, s.elem, value);
    }
}

/// Gathers the elements one stored word takes from the registers.
fn collect(q: *const [4]u128, regs: u3, size: Size, off: u32) u32 {
    const step = mve.qreg.bits(size) / 8;
    var word: u32 = 0;
    var k: u32 = 0;
    while (k < 4) : (k += step) {
        const s = interleave.slot(regs, size, off + k);
        word |= mve.qreg.elem(q[s.reg], size, s.elem) << @intCast(k * 8);
    }
    return word;
}

const test_bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const vldr = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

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

fn test_step(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = vldr.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn bytesAt(ram: *Ram, offset: usize) u128 {
    return std.mem.readInt(u128, ram.bytes[offset..][0..16], .little);
}

test "vld20.8 then vld21.8 de-interleave 32 bytes into q0 and q1" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    try test_step(&cpu, 0xFC91, 0x1E00);
    try test_step(&cpu, 0xFC91, 0x1E20);
    try std.testing.expectEqual(@as(u128, 0x1E1C1A18_16141210_0E0C0A08_06040200), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u128, 0x1F1D1B19_17151311_0F0D0B09_07050301), test_qreg.read(&cpu.fp.bank, 1));
    try std.testing.expectEqual(ram_base, cpu.regs.get(1));
}

test "vld21.16 {q2, q3}, [r2]! fills its half of the elements and adds 32 to Rn" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(2, ram_base);
    try test_step(&cpu, 0xFCB2, 0x5EA0);
    const q2 = test_qreg.read(&cpu.fp.bank, 2);
    try std.testing.expectEqual(@as(u32, 0x0908), test_qreg.elem(q2, .half, 2));
    try std.testing.expectEqual(@as(u32, 0x1514), test_qreg.elem(q2, .half, 5));
    try std.testing.expectEqual(@as(u32, 0), test_qreg.elem(q2, .half, 0));
    try std.testing.expectEqual(@as(u32, 0x0B0A), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 3), .half, 2));
    try std.testing.expectEqual(ram_base + 32, cpu.regs.get(2));
}

test "all four vld4x.32 patterns de-interleave 64 bytes" {
    var ram = counting();
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    for ([_]u16{ 0x1F01, 0x1F21, 0x1F41, 0x1F61 }) |hw2| {
        try test_step(&cpu, 0xFC91, hw2);
    }
    try std.testing.expectEqual(@as(u128, 0x33323130_23222120_13121110_03020100), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u128, 0x3F3E3D3C_2F2E2D2C_1F1E1D1C_0F0E0D0C), test_qreg.read(&cpu.fp.bank, 3));
}

test "vst40.8 to vst43.8 interleave q0..q3 back into memory" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    for (0..4) |r| {
        test_qreg.write(
            &cpu.fp.bank,
            @intCast(r),
            @as(u128, 0x0101_0101_0101_0101_0101_0101_0101_0101) * @as(u128, r + 1),
        );
    }
    for ([_]u16{ 0x1E01, 0x1E21, 0x1E41, 0x1E61 }) |hw2| {
        try test_step(&cpu, 0xFC81, hw2);
    }
    try std.testing.expectEqual(@as(u128, 0x04030201_04030201_04030201_04030201), bytesAt(&ram, 0));
    try std.testing.expectEqual(@as(u128, 0x04030201_04030201_04030201_04030201), bytesAt(&ram, 48));
}

test "vst20.32 then vst21.32 interleave q6 and q7 words" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base);
    test_qreg.write(&cpu.fp.bank, 6, 0xA3A3A3A3_A2A2A2A2_A1A1A1A1_A0A0A0A0);
    test_qreg.write(&cpu.fp.bank, 7, 0xB3B3B3B3_B2B2B2B2_B1B1B1B1_B0B0B0B0);
    try test_step(&cpu, 0xFC81, 0xDF00);
    try test_step(&cpu, 0xFC81, 0xDF20);
    try std.testing.expectEqual(@as(u128, 0xB1B1B1B1_A1A1A1A1_B0B0B0B0_A0A0A0A0), bytesAt(&ram, 0));
    try std.testing.expectEqual(@as(u128, 0xB3B3B3B3_A3A3A3A3_B2B2B2B2_A2A2A2A2), bytesAt(&ram, 16));
}

test "word interleaving store faults when the base is not word aligned" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(1, ram_base + 2);
    try std.testing.expectError(error.Unaligned, test_step(&cpu, 0xFC81, 0x1F01));
}

test "unclaimed: past Q7, size 3, pattern 2 of VLD2, PC, SP with writeback, Q8+" {
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0xFE00)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0xBE01)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x1F80)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC91, 0x1E40)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC9F, 0x1E00)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFCBD, 0x1E00)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFCD1, 0x1E00)) == null);
    try std.testing.expect(vldr.group.decode(wide(0xFC9D, 0x3EA1)) != null);
}
