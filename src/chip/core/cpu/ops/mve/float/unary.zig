//! MVE VABS and VNEG on F16 and F32 lanes (T1), predicated by VPR
//! (RA8EMU-23). hw1 is 1111 1111 1 D 11 size 01 and hw2 is Qd 0 0111 op 1
//! M 0 Qm 0, per QEMU's mve.decode and LLVM's assembler: op=0 is VABS,
//! op=1 is VNEG, size 1 is F16 and size 2 is F32; sizes 0 and 3 are left
//! unclaimed. D and M would name Q8 and above, so they must be zero. Both
//! only touch the sign bit and leave FPSCR alone; the lane semantics are in
//! src/chip/core/cpu/mve/float/float.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.float.Size;
const Unary = mve.float.Unary;

pub const group: op.Group = .{ .name = "mve_float_unary", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw1 with size (3:2) masked out.
    pub const hw1: u16 = 0xFFB1;
    pub const hw1_mask: u16 = 0xFFF3;
    /// hw2 with Qd (15:13), op (7) and Qm (3:1) masked out.
    pub const hw2: u16 = 0x0740;
    pub const hw2_mask: u16 = 0x1F71;
};

/// The fields one encoding names, or null when it names another op.
pub const Fields = struct { qd: u3, qm: u3, size: Size, op: Unary };

pub fn fields(instr: Instr) ?Fields {
    if (instr.size != 4 or instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    const size: Size = switch (instr.hw1 >> 2 & 3) {
        1 => .half,
        2 => .word,
        else => return null,
    };
    return .{
        .qd = @intCast(instr.hw2 >> 13 & 7),
        .qm = @intCast(instr.hw2 >> 1 & 7),
        .size = size,
        .op = if (instr.hw2 >> 7 & 1 == 1) .neg else .abs,
    };
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return run;
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const bank = &cpu.fp.bank;
    const old = mve.qreg.read(bank, f.qd);
    const m = mve.qreg.read(bank, f.qm);
    mve.qreg.write(bank, f.qd, mve.float.unary(old, m, f.size, f.op, mve_beats.mask(cpu)));
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const mve_float_unary = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = mve_float_unary.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

// q1 = {-1.0, 2.0, -0.0, signalling NaN with the sign set} as F32.
const mixed: u128 = 0xFF800001_80000000_40000000_BF800000;

test "vabs.f32 q0, q1 clears every sign bit and keeps a NaN payload" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, mixed);
    try test_run(&cpu, 0xFFB9, 0x0742);
    try std.testing.expectEqual(@as(u128, 0x7F800001_00000000_40000000_3F800000), test_qreg.read(&cpu.fp.bank, 0));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ioc);
}

test "vneg.f32 q0, q1 flips every sign bit" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, mixed);
    try test_run(&cpu, 0xFFB9, 0x07C2);
    try std.testing.expectEqual(@as(u128, 0x7F800001_00000000_C0000000_3F800000), test_qreg.read(&cpu.fp.bank, 0));
}

test "vneg.f16 q3, q5 and vabs.f16 q7, q6 work on half lanes" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 5, 0x3C00_BC00_3C00_BC00_3C00_BC00_3C00_BC00);
    try test_run(&cpu, 0xFFB5, 0x67CA);
    try std.testing.expectEqual(@as(u128, 0xBC00_3C00_BC00_3C00_BC00_3C00_BC00_3C00), test_qreg.read(&cpu.fp.bank, 3));
    test_qreg.write(&cpu.fp.bank, 6, 0xBC00_BC00_BC00_BC00_BC00_BC00_BC00_BC00);
    try test_run(&cpu, 0xFFB5, 0xE74C);
    try std.testing.expectEqual(@as(u128, 0x3C00_3C00_3C00_3C00_3C00_3C00_3C00_3C00), test_qreg.read(&cpu.fp.bank, 7));
}

test "the table routes the float forms here and integer VABS elsewhere" {
    for ([_][2]u16{ .{ 0xFFB9, 0x0742 }, .{ 0xFFB9, 0x07C2 }, .{ 0xFFB5, 0xE74C }, .{ 0xFFB5, 0x67CA } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_float_unary", hit.group);
    }
    try std.testing.expect(mve_float_unary.fields(wide(0xFFB9, 0x0342)) == null);
}

test "unclaimed: size 0 or 3, D set, or M set" {
    try std.testing.expect(mve_float_unary.fields(wide(0xFFB1, 0x0742)) == null);
    try std.testing.expect(mve_float_unary.fields(wide(0xFFBD, 0x0742)) == null);
    try std.testing.expect(mve_float_unary.fields(wide(0xFFF9, 0x0742)) == null);
    try std.testing.expect(mve_float_unary.fields(wide(0xFFB9, 0x0762)) == null);
}
