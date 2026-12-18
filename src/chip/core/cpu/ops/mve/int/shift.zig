//! MVE VSHL, VRSHL, VQSHL and VQRSHL: register (T1: Qd, Qm, Qn) and scalar
//! GPR (T2: Qda, Rm), predicated by VPR.
//! T1: hw1 111U 1111 0 D size Qn 0, hw2 Qd 0 0 1 0 R N 1 M Q Qm 0 (Qm holds
//! values, Qn per-lane shifts).
//! T2: hw1 111U 1110 0011 size R 1, hw2 Qda 1 1 1 1 0 Q 1 1 0 Rm (Rm[7:0] is
//! the signed shift applied to every lane of Qda; SP and PC stay unclaimed).
//! The saturating forms raise FPSCR.QC only from lanes the VPT block leaves
//! active. The lane semantics are in src/chip/core/cpu/mve/int/shift/shift.zig.
const std = @import("std");

const Cpu = @import("../../../cpu.zig").Cpu;
const Instr = @import("../../../instr.zig").Instr;
const mve = @import("../../../mve/all.zig");
const mve_beats = @import("../beats.zig");
const mve_int = @import("int.zig");
const op = @import("../../../op.zig");
const pair = @import("pair.zig");

const chip_root = @import("../../../../../root.zig");

const Size = mve.qreg.Size;
const Mode = mve.int.shift.Mode;

pub const group: op.Group = .{ .name = "mve_int_shift", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// T1 hw2 with Qd (15:13) and Qm (3:1) masked out, as mve_int.encodings.
    pub const vshl: u16 = 0x0440;
    pub const vrshl: u16 = 0x0540;
    pub const vqshl: u16 = 0x0450;
    pub const vqrshl: u16 = 0x0550;
    /// The R (rounding) and Q (saturating) bits of T1 hw2.
    pub const round_bit: u16 = 0x0100;
    pub const saturate_bit: u16 = 0x0010;
    /// T2 (vector by scalar GPR) masks and fixed bits.
    pub const scalar_hw1_mask: u16 = 0xEFF1;
    pub const scalar_hw1: u16 = 0xEE31;
    pub const scalar_hw2_mask: u16 = 0x1F70;
    pub const scalar_hw2: u16 = 0x1E60;
    pub const scalar_round_bit: u16 = 0x0002;
    pub const scalar_saturate_bit: u16 = 0x0080;
};

/// Whether `instr` is a T2 vector-by-scalar shift encoding.
pub fn isScalar(instr: Instr) bool {
    return instr.size == 4 and
        instr.hw1 & encodings.scalar_hw1_mask == encodings.scalar_hw1 and
        instr.hw2 & encodings.scalar_hw2_mask == encodings.scalar_hw2;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (isScalar(instr)) return decodeScalar(instr);
    if (instr.hw1 & mve_int.encodings.hw1_mask != mve_int.encodings.hw1) return null;
    const size = instr.hw1 >> 4 & 3;
    if (size == 3) return null;
    const tail = instr.hw2 & mve_int.encodings.hw2_mask;
    if (tail & ~(encodings.round_bit | encodings.saturate_bit) != encodings.vshl) return null;
    const key = modeKey(
        instr.hw1 >> 12 & 1 == 1,
        tail & encodings.round_bit != 0,
        tail & encodings.saturate_bit != 0,
    );
    return switch (key) {
        inline else => |k| switch (size) {
            0 => execFor(.byte, comptime modeOf(k)),
            1 => execFor(.half, comptime modeOf(k)),
            else => execFor(.word, comptime modeOf(k)),
        },
    };
}

fn decodeScalar(instr: Instr) ?op.Exec {
    const size = instr.hw1 >> 2 & 3;
    const rm = instr.hw2 & 0xF;
    if (size == 3 or rm == 13 or rm == 15) return null;
    const key = modeKey(
        instr.hw1 >> 12 & 1 == 1,
        instr.hw1 & encodings.scalar_round_bit != 0,
        instr.hw2 & encodings.scalar_saturate_bit != 0,
    );
    return switch (key) {
        inline else => |k| switch (size) {
            0 => execScalarFor(.byte, comptime modeOf(k)),
            1 => execScalarFor(.half, comptime modeOf(k)),
            else => execScalarFor(.word, comptime modeOf(k)),
        },
    };
}

fn modeKey(unsigned: bool, round: bool, saturate: bool) u3 {
    return @as(u3, @intFromBool(unsigned)) << 2 | @as(u3, @intFromBool(round)) << 1 | @intFromBool(saturate);
}

fn modeOf(key: u3) Mode {
    return .{ .unsigned = key & 4 != 0, .round = key & 2 != 0, .saturate = key & 1 != 0 };
}

fn execFor(comptime size: Size, comptime mode: Mode) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = mve_int.regs(instr);
            const values = mve.qreg.read(&cpu.fp.bank, r[2]);
            const shifts = mve.qreg.read(&cpu.fp.bank, r[1]);
            const result = mve.int.shift.byRegister(values, shifts, size, mode);
            if (mode.saturate) {
                const live = pair.activeLanes(mve_beats.mask(cpu), size);
                if (mve.int.shift.byRegister(values & live, shifts, size, mode).saturated) cpu.fp.fpscr.qc = 1;
            }
            mve_int.writePredicated(cpu, r[0], result.value);
        }
    }.exec;
}

fn execScalarFor(comptime size: Size, comptime mode: Mode) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const qda: u3 = @intCast(instr.hw2 >> 13);
            const amount: i8 = @bitCast(@as(u8, @truncate(cpu.regs.get(@intCast(instr.hw2 & 0xF)))));
            const values = mve.qreg.read(&cpu.fp.bank, qda);
            const result = mve.int.shift.byImmediate(values, amount, size, mode);
            if (mode.saturate) {
                const live = pair.activeLanes(mve_beats.mask(cpu), size);
                if (mve.int.shift.byImmediate(values & live, amount, size, mode).saturated) cpu.fp.fpscr.qc = 1;
            }
            mve_int.writePredicated(cpu, qda, result.value);
        }
    }.exec;
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_shift = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = test_shift.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

/// Q1 holds the values (Qm) and Q2 the shifts (Qn) for `op q0, q1, q2`.
fn loaded(values: u128, shifts: u128) test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, values);
    test_qreg.write(&cpu.fp.bank, 2, shifts);
    return cpu;
}

fn q0(cpu: *const test_Cpu) u128 {
    return test_qreg.read(&cpu.fp.bank, 0);
}

test "vshl.s8 shifts left and right by each lane's signed byte" {
    var cpu = loaded(0x80_01, 0xFF_03);
    try run(&cpu, 0xEF04, 0x0442);
    try std.testing.expectEqual(@as(u128, 0xC0_08), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
}

test "vrshl.s8 rounds a right shift" {
    var cpu = loaded(0x05, 0xFF);
    try run(&cpu, 0xEF04, 0x0542);
    try std.testing.expectEqual(@as(u128, 0x03), q0(&cpu));
}

test "vqshl.u8 and vqrshl.s16 saturate and raise QC" {
    var cpu = loaded(0x80, 0x01);
    try run(&cpu, 0xFF04, 0x0452);
    try std.testing.expectEqual(@as(u128, 0xFF), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
    cpu = loaded(0x4000, 0x0001);
    try run(&cpu, 0xEF14, 0x0552);
    try std.testing.expectEqual(@as(u128, 0x7FFF), q0(&cpu));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.qc);
}

test "a masked-off lane that would saturate leaves QC clear" {
    var cpu = loaded(0x80_00, 0x01_01);
    cpu.fp.vpr = chip_root.core.cpu.mve.vpt.open(.{ .p0 = 0xFFFD }, 0b1000);
    try run(&cpu, 0xFF04, 0x0452);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.qc);
    try std.testing.expectEqual(@as(u128, 0), q0(&cpu) & 0xFF00);
}

test "vshl.s32 q0, q7, q0 takes values from hw2 and shifts from hw1" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 7, 0x1);
    test_qreg.write(&cpu.fp.bank, 0, 0x4);
    try run(&cpu, 0xEF20, 0x044E);
    try std.testing.expectEqual(@as(u128, 0x10), q0(&cpu));
}

test "the table routes the T1 and T2 encodings here" {
    for ([_][2]u16{
        .{ 0xEF14, 0x0442 }, .{ 0xFF24, 0x0542 }, .{ 0xEF04, 0x0452 }, .{ 0xFF24, 0x0552 },
        .{ 0xEE31, 0x1E63 }, .{ 0xFE37, 0x1E63 }, .{ 0xFE39, 0x1EE3 }, .{ 0xEE3B, 0x1EE3 },
    }) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_int_shift", hit.group);
    }
}

test "T2 scalar shifts disassemble cleanly and refuse SP, PC and size 3" {
    const out = chip_root.core.cpu.text.disasm.one(wide(0xEE3B, 0x1EE3)).?;
    try std.testing.expectEqualStrings("vqrshl.s32 q0, r3", out.slice());
    try std.testing.expect(test_shift.group.decode(wide(0xEE3D, 0x1EE3)) == null); // size 3
    try std.testing.expect(test_shift.group.decode(wide(0xEE3B, 0x1EED)) == null); // SP
    try std.testing.expect(test_shift.group.decode(wide(0xEE3B, 0x1EEF)) == null); // PC
}

test "unclaimed: size 3, Q8+, the pairwise space" {
    try std.testing.expect(test_shift.group.decode(wide(0xEF34, 0x0442)) == null);
    try std.testing.expect(test_shift.group.decode(wide(0xEF44, 0x0442)) == null);
    try std.testing.expect(test_shift.group.decode(wide(0xEF04, 0x0462)) == null);
    try std.testing.expect(test_shift.group.decode(wide(0xEF04, 0x0642)) == null);
}
