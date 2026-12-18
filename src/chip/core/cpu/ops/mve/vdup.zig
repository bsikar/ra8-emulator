//! MVE VDUP (T1): every element of Qd set to the low bits of Rt
//! (RA8EMU-25). The encoding is 1110 1110 1 B 1 0 Qd 0 then Rt 1011 0 0 E 1
//! 0000, with B:E picking the size (00 word, 01 half, 10 byte, 11 undefined),
//! per LLVM's assembler and the Arm ARM (DDI0553). VDUP is predicated
//! element-wise, so it writes through the VPT element mask and advances the
//! block. Rt of 13 or 15 is UNPREDICTABLE and left unclaimed.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_int = @import("int/int.zig");
const op = @import("../../op.zig");
const scalar = @import("int/scalar.zig");

const chip_root = @import("../../../../root.zig");

const Size = mve.qreg.Size;

pub const group: op.Group = .{ .name = "mve_vdup", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const hw1_mask: u16 = 0xFFB1;
    pub const hw1: u16 = 0xEEA0;
    pub const hw2_mask: u16 = 0x0FDF;
    pub const hw2: u16 = 0x0B10;
};

/// The element size B:E selects, or null for the undefined 11.
pub fn sizeOf(instr: Instr) ?Size {
    const b = instr.hw1 >> 6 & 1;
    const e = instr.hw2 >> 5 & 1;
    return switch (b << 1 | e) {
        0b00 => .word,
        0b01 => .half,
        0b10 => .byte,
        else => null,
    };
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const rt = instr.hw2 >> 12;
    if (rt == 13 or rt == 15) return null;
    const size = sizeOf(instr) orelse return null;
    return switch (size) {
        .byte => execFor(.byte),
        .half => execFor(.half),
        .word => execFor(.word),
    };
}

fn execFor(comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const qd: u3 = @intCast(instr.hw1 >> 1 & 7);
            const value = scalar.splat(cpu.regs.get(@intCast(instr.hw2 >> 12)), size);
            mve_int.writePredicated(cpu, qd, value);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const vdup = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

const it_state = chip_root.core.cpu.it_state;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = vdup.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

test "vdup.32 q0, r1 fills every word" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(1, 0xDEAD_BEEF);
    try run(&cpu, 0xEEA0, 0x1B10);
    try std.testing.expectEqual(@as(u128, 0xDEADBEEF_DEADBEEF_DEADBEEF_DEADBEEF), test_qreg.read(&cpu.fp.bank, 0));
}

test "vdup.16 and vdup.8 keep only the low bits" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(1, 0x1234_5678);
    try run(&cpu, 0xEEA0, 0x1B30);
    try std.testing.expectEqual(@as(u128, 0x5678_5678_5678_5678_5678_5678_5678_5678), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xEEE4, 0x1B10);
    try std.testing.expectEqual(@as(u128, 0x7878_7878_7878_7878_7878_7878_7878_7878), test_qreg.read(&cpu.fp.bank, 2));
}

test "vdup.32 q7, r12 reads both register fields" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(12, 5);
    try run(&cpu, 0xEEAE, 0xCB10);
    try std.testing.expectEqual(@as(u32, 5), test_qreg.elem(test_qreg.read(&cpu.fp.bank, 7), .word, 3));
}

test "vdup inside a VPT block writes only the active lanes and advances" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(1, 0xFFFF_FFFF);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x00F0 }, 0b1000);
    try run(&cpu, 0xEEA0, 0x1B10);
    try std.testing.expectEqual(@as(u128, 0xFFFF_FFFF) << 32, test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expect(!vpt.inBlock(cpu.fp.vpr));
}

test "vdup resumes after beat A0 and clears ECI" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(1, 0xFFFF_FFFF);
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, 0x10);
    try run(&cpu, 0xEEA0, 0x1B10);
    try std.testing.expectEqual(
        @as(u128, 0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000_0000),
        test_qreg.read(&cpu.fp.bank, 0),
    );
    try std.testing.expectEqual(@as(u8, 0), it_state.get(cpu.regs.xpsr));
}

test "the table routes VDUP here" {
    const hit = test_decode.decode(wide(0xEEE0, 0x1B10)) orelse return error.NotClaimed;
    try std.testing.expectEqualStrings("mve_vdup", hit.group);
}

test "unclaimed: B:E of 11, Rt of 13 and 15" {
    try std.testing.expect(vdup.group.decode(wide(0xEEE0, 0x1B30)) == null);
    try std.testing.expect(vdup.group.decode(wide(0xEEA0, 0xDB10)) == null);
    try std.testing.expect(vdup.group.decode(wide(0xEEA0, 0xFB10)) == null);
}
