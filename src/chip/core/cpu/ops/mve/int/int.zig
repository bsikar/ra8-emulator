//! MVE VADD, VSUB and VMUL (vector, T1), predicated by VPR (RA8EMU-25).
//! hw1 is 111U 1111 0 D size Qn 0 and hw2 is Qd 0 1000 N 1 M 0 Qm 0 for
//! VADD (U=0) and VSUB (U=1), or Qd 0 1001 N 1 M 1 Qm 0 for VMUL (U=0).
//! D, N and M would name Q8 and above, which do not exist, so they must be
//! zero; size 0b11 is another instruction. The result is written only to
//! the bytes the VPT block enables, and the block advances as each one
//! retires. The lane semantics are in src/chip/core/cpu/mve/int/int.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;

const chip_root = @import("../../../../../root.zig");

pub const mulh = @import("mulh.zig");
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");
pub const pair = @import("pair.zig");
pub const scalar = @import("scalar.zig");
pub const shift = @import("shift.zig");
pub const vmla = @import("vmla.zig");
pub const vqdmlah = @import("vqdmlah.zig");

const Size = mve.qreg.Size;
const Op = mve.int.Op;

pub const group: op.Group = .{ .name = "mve_int", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with U (bit 12), size (5:4) and Qn (3:1) masked out.
    pub const hw1: u16 = 0xEF00;
    pub const hw1_mask: u16 = 0xEFC1;
    /// hw2 with Qd (15:13) and Qm (3:1) masked out.
    pub const hw2_mask: u16 = 0x1FF1;
    pub const add_sub_hw2: u16 = 0x0840;
    pub const mul_hw2: u16 = 0x0950;
};

/// The Q register numbers an instruction names: d, n and m.
pub fn regs(instr: Instr) [3]u3 {
    return .{ @intCast(instr.hw2 >> 13), @intCast(instr.hw1 >> 1 & 7), @intCast(instr.hw2 >> 1 & 7) };
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    const size = instr.hw1 >> 4 & 3;
    if (size == 3) return null;
    const unsigned = instr.hw1 >> 12 & 1 == 1;
    const tail = instr.hw2 & encodings.hw2_mask;
    const which: Op = if (tail == encodings.add_sub_hw2)
        (if (unsigned) .sub else .add)
    else if (tail == encodings.mul_hw2 and !unsigned) .mul else return null;
    return switch (which) {
        inline else => |w| switch (size) {
            0 => execFor(w, .byte),
            1 => execFor(w, .half),
            else => execFor(w, .word),
        },
    };
}

fn execFor(comptime which: Op, comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = regs(instr);
            const bank = &cpu.fp.bank;
            const result = mve.int.lanewise(mve.qreg.read(bank, r[1]), mve.qreg.read(bank, r[2]), size, which);
            writePredicated(cpu, r[0], result);
        }
    }.exec;
}

/// Writes Qd under the VPT block's byte mask, then advances the block.
pub fn writePredicated(cpu: *Cpu, qd: u3, value: u128) void {
    const bank = &cpu.fp.bank;
    const mask = mve_beats.mask(cpu);
    mve.qreg.write(bank, qd, mve.predicate.merge(mve.qreg.read(bank, qd), value, mask));
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_int = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_int.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x0000_0004_0000_0003_0000_0002_FFFF_FFFF);
    test_qreg.write(&cpu.fp.bank, 2, 0x0000_0010_0000_0010_0000_0010_0000_0002);
    return cpu;
}

test "vadd.i32, vsub.i32 and vmul.i32 q0, q1, q2" {
    var cpu = loaded();
    try run(&cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_0000_0013_0000_0012_0000_0001), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xFF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0xFFFF_FFF4_FFFF_FFF3_FFFF_FFF2_FFFF_FFFD), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xEF22, 0x0954);
    try std.testing.expectEqual(@as(u128, 0x0000_0040_0000_0030_0000_0020_FFFF_FFFE), test_qreg.read(&cpu.fp.bank, 0));
}

test "vadd.i8 wraps each byte lane" {
    var cpu = loaded();
    try run(&cpu, 0xEF02, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0014_0000_0013_0000_0012_FFFF_FF01), test_qreg.read(&cpu.fp.bank, 0));
}

test "register fields: vadd.i32 q7, q0, q0 / q0, q7, q0 / q0, q0, q7" {
    try std.testing.expectEqual([3]u3{ 7, 0, 0 }, mve_int.regs(wide(0xEF20, 0xE840)));
    try std.testing.expectEqual([3]u3{ 0, 7, 0 }, mve_int.regs(wide(0xEF2E, 0x0840)));
    try std.testing.expectEqual([3]u3{ 0, 0, 7 }, mve_int.regs(wide(0xEF20, 0x084E)));
}

test "inside vpste the first add writes P0 lanes and the second the rest" {
    var cpu = loaded();
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0x00FF }, 0b1100);
    try run(&cpu, 0xEF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0x0000_0000_0000_0000_0000_0012_0000_0001), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xFF22, 0x0844);
    try std.testing.expectEqual(@as(u128, 0xFFFF_FFF4_FFFF_FFF3_0000_0012_0000_0001), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expect(!chip_root.core.cpu.mve.vpt.inBlock(cpu.fp.vpr));
}

test "the table routes the T1 encodings here" {
    for ([_][2]u16{ .{ 0xEF12, 0x0844 }, .{ 0xFF02, 0x0844 }, .{ 0xEF22, 0x0954 } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_int", hit.group);
    }
}

test "unclaimed: size 3, D/N/M set, VMUL with U, other hw2" {
    try std.testing.expect(mve_int.group.decode(wide(0xEF32, 0x0844)) == null);
    try std.testing.expect(mve_int.group.decode(wide(0xEF62, 0x0844)) == null);
    try std.testing.expect(mve_int.group.decode(wide(0xEF22, 0x08C4)) == null);
    try std.testing.expect(mve_int.group.decode(wide(0xEF22, 0x0864)) == null);
    try std.testing.expect(mve_int.group.decode(wide(0xFF22, 0x0954)) == null);
    try std.testing.expect(mve_int.group.decode(wide(0xEF22, 0x0845)) == null);
}
