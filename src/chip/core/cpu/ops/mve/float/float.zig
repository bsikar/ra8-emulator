//! MVE VADD, VSUB, VMUL and VABD on F16 and F32 lanes (vector, T1),
//! predicated by VPR (RA8EMU-23). hw1 is 111U 1111 0 D op sz Qn 0 and hw2
//! is Qd 0 1101 N 1 M x Qm 0: VADD is U=0 op=0 x=0, VSUB is U=0 op=1 x=0,
//! VMUL is U=1 op=0 x=1 and VABD is U=1 op=1 x=0. sz=1 is F16. D, N and M
//! would name Q8 and above, so they must be zero. The lane semantics,
//! flags and predication rule are in src/chip/core/cpu/mve/float/float.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;

const chip_root = @import("../../../../../root.zig");

pub const cvt = @import("cvt/cvt.zig");
pub const fma = @import("fma.zig");
const Instr = @import("../../../instr.zig").Instr;
pub const maxnm = @import("maxnm.zig");
pub const maxnma = @import("maxnma.zig");
pub const maxnmv = @import("maxnmv.zig");
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const mve_int = @import("../int/int.zig");
const op = @import("../../../op.zig");
pub const rint = @import("rint.zig");
pub const scalar = @import("scalar.zig");
pub const unary = @import("unary.zig");
pub const vcadd = @import("vcadd.zig");
pub const vcmla = @import("vcmla.zig");
pub const vcmul = @import("vcmul.zig");

const Size = mve.float.Size;
const Op = mve.float.Op;

pub const group: op.Group = .{ .name = "mve_float", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with U (bit 12), op (5), sz (4) and Qn (3:1) masked out.
    pub const hw1: u16 = 0xEF00;
    pub const hw1_mask: u16 = 0xEFC1;
    /// hw2 with Qd (15:13) and Qm (3:1) masked out.
    pub const hw2_mask: u16 = 0x1FF1;
    pub const plain_hw2: u16 = 0x0D40;
    pub const mul_hw2: u16 = 0x0D50;
};

/// The operation an encoding names, or null when it names another one.
pub fn which(instr: Instr) ?Op {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    const unsigned = instr.hw1 >> 12 & 1 == 1;
    const second = instr.hw1 >> 5 & 1 == 1;
    const tail = instr.hw2 & encodings.hw2_mask;
    if (tail == encodings.plain_hw2) {
        if (!unsigned) return if (second) .sub else .add;
        return if (second) .abd else null;
    }
    if (tail == encodings.mul_hw2 and unsigned and !second) return .mul;
    return null;
}

fn decode(instr: Instr) ?op.Exec {
    const w = which(instr) orelse return null;
    const half = instr.hw1 >> 4 & 1 == 1;
    return switch (w) {
        inline else => |c| if (half) execFor(c, .half) else execFor(c, .word),
    };
}

fn execFor(comptime w: Op, comptime size: Size) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = mve_int.regs(instr);
            const bank = &cpu.fp.bank;
            const old = mve.qreg.read(bank, r[0]);
            const n = mve.qreg.read(bank, r[1]);
            const m = mve.qreg.read(bank, r[2]);
            const result = mve.float.binary(old, n, m, size, w, mve_beats.mask(cpu), &cpu.fp.fpscr);
            mve.qreg.write(bank, r[0], result);
            mve_beats.finish(cpu);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_float = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_float.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

// q1 = {1, 2, 3, 4} and q2 = {2, 2, 2, 2} as F32, low lane first.
fn loaded() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x40800000_40400000_40000000_3F800000);
    test_qreg.write(&cpu.fp.bank, 2, 0x40000000_40000000_40000000_40000000);
    return cpu;
}

test "vadd, vsub, vmul and vabd .f32 q0, q1, q2" {
    var cpu = loaded();
    try run(&cpu, 0xEF02, 0x0D44);
    try std.testing.expectEqual(@as(u128, 0x40C00000_40A00000_40800000_40400000), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xEF22, 0x0D44);
    try std.testing.expectEqual(@as(u128, 0x40000000_3F800000_00000000_BF800000), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xFF02, 0x0D54);
    try std.testing.expectEqual(@as(u128, 0x41000000_40C00000_40800000_40000000), test_qreg.read(&cpu.fp.bank, 0));
    try run(&cpu, 0xFF22, 0x0D44);
    try std.testing.expectEqual(@as(u128, 0x40000000_3F800000_00000000_3F800000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vmul.f16 q7, q1, q2 works on half lanes" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x4400_4200_4000_3C00_4400_4200_4000_3C00);
    test_qreg.write(&cpu.fp.bank, 2, 0x4000_4000_4000_4000_4000_4000_4000_4000);
    try run(&cpu, 0xFF12, 0xED54);
    try std.testing.expectEqual(@as(u128, 0x4800_4600_4400_4000_4800_4600_4400_4000), test_qreg.read(&cpu.fp.bank, 7));
}

test "an invalid operation raises IOC in FPSCR" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0x7F800000);
    test_qreg.write(&cpu.fp.bank, 2, 0x7F800000);
    try run(&cpu, 0xEF22, 0x0D44);
    try std.testing.expectEqual(@as(u32, 0x7FC00000), @as(u32, @truncate(test_qreg.read(&cpu.fp.bank, 0))));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ioc);
}

test "inside vpst only the P0 lanes are written" {
    var cpu = loaded();
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0x00FF }, 0b1000);
    try run(&cpu, 0xEF02, 0x0D44);
    try std.testing.expectEqual(@as(u128, 0x40800000_40400000), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expect(!chip_root.core.cpu.mve.vpt.inBlock(cpu.fp.vpr));
}

test "the table routes the T1 encodings here" {
    for ([_][2]u16{
        .{ 0xEF02, 0x0D44 },
        .{ 0xEF22, 0x0D44 },
        .{ 0xFF02, 0x0D54 },
        .{ 0xFF22, 0x0D44 },
        .{ 0xEF12, 0x0D44 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float", hit.group);
    }
}

test "unclaimed: D/N/M set, VMUL with op, the mul tail without U, other hw2" {
    try std.testing.expect(mve_float.group.decode(wide(0xEF42, 0x0D44)) == null);
    try std.testing.expect(mve_float.group.decode(wide(0xEF02, 0x0DC4)) == null);
    try std.testing.expect(mve_float.group.decode(wide(0xEF02, 0x0D64)) == null);
    try std.testing.expect(mve_float.group.decode(wide(0xFF22, 0x0D54)) == null);
    try std.testing.expect(mve_float.group.decode(wide(0xEF02, 0x0D54)) == null);
    try std.testing.expect(mve_float.group.decode(wide(0xEF02, 0x0D45)) == null);
}
