//! MVE VMLA and VMLAS (vector by scalar, T1), predicated by VPR
//! (RA8EMU-25). hw1 is 111U 1110 0 D size Qn 1 (as VMULH) and hw2 is
//! Qda S 1 1 1 0 N 1 M 0 Rm, S selecting VMLAS, per LLVM's assembler, which
//! always writes U as 0; the result is modulo the lane width, so U changes
//! nothing. Qda is read and written. Rm of SP or PC is CONSTRAINED
//! UNPREDICTABLE and left unclaimed. Lane semantics are in
//! src/chip/core/cpu/mve/int/mul/mul.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mulh = @import("mulh.zig");
const mve = @import("../../../mve/all.zig");
const mve_int = @import("int.zig");
const op = @import("../../../op.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.qreg.Size;
const ScalarForm = mve.int.mul.ScalarForm;

pub const group: op.Group = .{ .name = "mve_int_vmla", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// hw2 with Qda (15:13) and Rm (3:0) masked out.
    pub const hw2_mask: u16 = 0x1FF0;
    pub const vmla: u16 = 0x0E40;
    pub const vmlas: u16 = 0x1E40;
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & mve_int.encodings.hw1_mask != mulh.encodings.mulh_hw1) return null;
    const size = instr.hw1 >> 4 & 3;
    if (size == 3) return null;
    const rm = instr.hw2 & 0xF;
    if (rm == 13 or rm == 15) return null;
    const tail = instr.hw2 & encodings.hw2_mask;
    const form: ScalarForm = if (tail == encodings.vmla)
        .vmla
    else if (tail == encodings.vmlas)
        .vmlas
    else
        return null;
    return switch (form) {
        inline else => |f| switch (size) {
            0 => execFor(.byte, f),
            1 => execFor(.half, f),
            else => execFor(.word, f),
        },
    };
}

fn execFor(comptime size: Size, comptime form: ScalarForm) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const qda: u3 = @intCast(instr.hw2 >> 13);
            const qn: u3 = @intCast(instr.hw1 >> 1 & 7);
            const scalar = cpu.regs.get(@intCast(instr.hw2 & 0xF));
            const da = mve.qreg.read(&cpu.fp.bank, qda);
            const n = mve.qreg.read(&cpu.fp.bank, qn);
            mve_int.writePredicated(cpu, qda, mve.int.mul.multiplyAddScalar(da, n, scalar, size, form));
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_vmla = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = test_vmla.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

/// Q0 accumulates, Q1 is the vector and R2 the scalar for `op q0, q1, r2`.
fn loaded(da: u128, n: u128, scalar: u32) test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, da);
    test_qreg.write(&cpu.fp.bank, 1, n);
    cpu.regs.set(2, scalar);
    return cpu;
}

fn q0(cpu: *const test_Cpu) u128 {
    return test_qreg.read(&cpu.fp.bank, 0);
}

test "vmla.i8 adds the vector times the scalar into Qda" {
    var cpu = loaded(0xFF_01, 0x01_03, 0x1_02);
    try run(&cpu, 0xEE03, 0x0E42);
    try std.testing.expectEqual(@as(u128, 0x01_07), q0(&cpu));
}

test "vmlas.i16 multiplies Qda by the vector and adds the scalar to every lane" {
    var cpu = loaded(0x0001_0002, 0x0003_0003, 0x5);
    try run(&cpu, 0xEE13, 0x1E42);
    try std.testing.expectEqual(@as(u128, 0x0005_0005_0005_0005_0005_0005_0008_000B), q0(&cpu));
}

test "vmla.i32 q0, q7, r12 takes Qn from hw1 and Rm from hw2" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 7, 0x2);
    cpu.regs.set(12, 0x10);
    try run(&cpu, 0xEE2F, 0x0E4C);
    try std.testing.expectEqual(@as(u128, 0x20), q0(&cpu));
}

test "a masked-off lane keeps its accumulator" {
    var cpu = loaded(0x11_11, 0x01_01, 0x1);
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0xFFFD }, 0b1000);
    try run(&cpu, 0xEE03, 0x0E42);
    try std.testing.expectEqual(@as(u128, 0x11_12), q0(&cpu) & 0xFFFF);
}

test "the table routes the T1 encodings here" {
    for ([_][2]u16{ .{ 0xEE03, 0x0E42 }, .{ 0xEE23, 0x1E42 }, .{ 0xEE2F, 0x1E4E } }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_int_vmla", hit.group);
    }
}

test "unclaimed: size 3, Rm SP or PC, the VMULH tail" {
    try std.testing.expect(test_vmla.group.decode(wide(0xEE33, 0x0E42)) == null);
    try std.testing.expect(test_vmla.group.decode(wide(0xEE03, 0x0E4D)) == null);
    try std.testing.expect(test_vmla.group.decode(wide(0xEE03, 0x0E4F)) == null);
    try std.testing.expect(test_vmla.group.decode(wide(0xEE03, 0x0E05)) == null);
}

test "VMLA is marked beat_wise and resumes from ECI a0 without INVSTATE" {
    const hit = test_decode.decode(wide(0xEE23, 0x0E42)) orelse return error.NotClaimed;
    try std.testing.expectEqual(hit.eci, .beat_wise);
    var cpu = loaded(0x0000_0001_0000_0001_0000_0001_0000_0001, 0x0000_0002_0000_0002_0000_0002_0000_0002, 3);
    cpu.fp.cpacr = chip_root.core.cpu.fpu.cpacr.full_access;
    cpu.regs.xpsr = chip_root.core.cpu.it_state.put(cpu.regs.xpsr, 0x10);
    try hit.exec(&cpu, wide(0xEE23, 0x0E42));
    try std.testing.expectEqual(@as(u128, 0x0000_0007_0000_0007_0000_0007_0000_0001), q0(&cpu));
}
