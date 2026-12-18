//! The FPv5 single-operand data-processing instructions (T1), single and
//! double precision: VMOV (immediate), VMOV (register), VABS, VNEG and
//! VSQRT. VMOV, VABS and VNEG move bits and leave FPSCR alone; VSQRT runs
//! the pure fpu.sqrt with the core's FPSCR.
//!
//! hw1 is 1110 1110 1 D 11 opc2 and hw2 is Vd 101 sz o 1 M 0 Vm, except the
//! immediate form, where opc2 is imm4H, hw2 bits 7:4 are 0000 and Vm is
//! imm4L. Registers are Vx:X in single precision and X:Vx in double, so a
//! double naming D16+ stays unclaimed, as do the should-be-zero bits of
//! the immediate form and every opc2 this group does not decode (VCMP,
//! VCVT, VRINT and the rest of the space). Half precision (hw2 bits 11-8
//! 1001) covers VMOV (immediate), VABS, VNEG and VSQRT on S[x]<15:0>,
//! writing Zeros(16):result; VMOV (register) has no half form.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const fpu = @import("../../fpu/all.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const Format = fpu.format.Format;
const fp_regs = @import("regs.zig");

pub const group: op.Group = .{ .name = "fp_unary", .decode = decode, .oracle = false };

pub const Kind = enum { mov_imm, mov, abs, neg, sqrt };

/// The operation opc2 (hw1 bits 3:0) and hw2 bits 7:6 select.
pub fn kindOf(instr: Instr) ?Kind {
    const opc2 = instr.hw1 & 0xF;
    const low = instr.hw2 >> 4 & 0xF;
    if (low == 0) return .mov_imm;
    if (low & 0b0100 == 0) return null;
    const o = low & 0b1000 != 0;
    return switch (opc2) {
        0b0000 => if (o) .abs else .mov,
        0b0001 => if (o) .sqrt else .neg,
        else => null,
    };
}

pub const Fields = struct { d: u5, m: u5 };

pub fn fields(instr: Instr, double: bool) Fields {
    const vd: u5 = @intCast(instr.hw2 >> 12 & 0xF);
    const vm: u5 = @intCast(instr.hw2 & 0xF);
    const d: u5 = @intCast(instr.hw1 >> 6 & 1);
    const m: u5 = @intCast(instr.hw2 >> 5 & 1);
    if (double) return .{ .d = d << 4 | vd, .m = m << 4 | vm };
    return .{ .d = vd << 1 | d, .m = vm << 1 | m };
}

/// imm4H:imm4L, the VFPExpandImm input of the immediate form.
pub fn imm8(instr: Instr) u8 {
    return @intCast((instr.hw1 & 0xF) << 4 | (instr.hw2 & 0xF));
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & 0xFFB0 != 0xEEB0) return null;
    const half = instr.hw2 & 0x0F10 == 0x0900;
    if (!half and instr.hw2 & 0x0E10 != 0x0A00) return null;
    const kind = kindOf(instr) orelse return null;
    if (half) return switch (kind) {
        .mov => null,
        inline else => |k| execFor(k, fpu.format.half),
    };
    const double = instr.hw2 >> 8 & 1 == 1;
    if (double) {
        const f = fields(instr, true);
        if (f.d > 15 or (kind != .mov_imm and f.m > 15)) return null;
    }
    return switch (kind) {
        inline else => |k| if (double) execFor(k, fpu.format.double) else execFor(k, fpu.format.single),
    };
}

fn execFor(comptime kind: Kind, comptime fmt: Format) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = fields(instr, comptime fmt.width() == 64);
            const bank = &cpu.fp.bank;
            const value = fp_regs.read(fmt, bank, r.m);
            const result: fmt.Bits() = switch (kind) {
                .mov_imm => fpu.imm.expandImm(fmt, imm8(instr)),
                .mov => value,
                .abs => value & ~sign(fmt),
                .neg => value ^ sign(fmt),
                .sqrt => fpu.sqrt.sqrt(fmt, value, &cpu.fp.fpscr),
            };
            fp_regs.write(fmt, bank, r.d, result);
        }
    }.exec;
}

fn sign(comptime fmt: Format) fmt.Bits() {
    return @as(fmt.Bits(), 1) << (comptime fmt.width() - 1);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

const fp_unary = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = fp_unary.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined };
}

fn fpscrBits(cpu: *const test_Cpu) u32 {
    return @bitCast(cpu.fp.fpscr);
}

test "vmov.f32 s0, #1.0 and vmov.f64 d1, #-2.0" {
    var cpu = fresh();
    try run(&cpu, 0xEEB7, 0x0A00);
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), cpu.fp.bank.readS(0));
    try run(&cpu, 0xEEB8, 0x1B00);
    try std.testing.expectEqual(@as(u64, 0xC000_0000_0000_0000), cpu.fp.bank.readD(1));
}

test "vmov.f32 s1, s2 copies a signalling NaN untouched" {
    var cpu = fresh();
    cpu.fp.bank.writeS(2, 0x7F80_0001);
    try run(&cpu, 0xEEF0, 0x0A41);
    try std.testing.expectEqual(@as(u32, 0x7F80_0001), cpu.fp.bank.readS(1));
    try std.testing.expectEqual(@as(u32, @bitCast(Fpscr{})), fpscrBits(&cpu));
}

test "vabs.f64 d0, d1 clears the sign and raises nothing on a NaN" {
    var cpu = fresh();
    cpu.fp.bank.writeD(1, 0xFFF0_0000_0000_0001);
    try run(&cpu, 0xEEB0, 0x0BC1);
    try std.testing.expectEqual(@as(u64, 0x7FF0_0000_0000_0001), cpu.fp.bank.readD(0));
    try std.testing.expectEqual(@as(u32, @bitCast(Fpscr{})), fpscrBits(&cpu));
}

test "vneg.f32 s0, s1 flips the sign" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x4000_0000);
    try run(&cpu, 0xEEB1, 0x0A60);
    try std.testing.expectEqual(@as(u32, 0xC000_0000), cpu.fp.bank.readS(0));
}

test "vsqrt.f32 s0, s1 and the default NaN with IOC on a negative" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x4080_0000);
    try run(&cpu, 0xEEB1, 0x0AE0);
    try std.testing.expectEqual(@as(u32, 0x4000_0000), cpu.fp.bank.readS(0));
    cpu.fp.bank.writeS(1, 0xBF80_0000);
    try run(&cpu, 0xEEB1, 0x0AE0);
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ioc);
}

test "vsqrt.f64 d2, d3" {
    var cpu = fresh();
    cpu.fp.bank.writeD(3, 0x4022_0000_0000_0000);
    try run(&cpu, 0xEEB1, 0x2BC3);
    try std.testing.expectEqual(@as(u64, 0x4008_0000_0000_0000), cpu.fp.bank.readD(2));
}

test "fields and imm8" {
    try std.testing.expectEqual(fp_unary.Fields{ .d = 1, .m = 2 }, fp_unary.fields(wide(0xEEF0, 0x0A41), false));
    try std.testing.expectEqual(fp_unary.Fields{ .d = 16, .m = 17 }, fp_unary.fields(wide(0xEEF0, 0x0B61), true));
    try std.testing.expectEqual(@as(u8, 0x70), fp_unary.imm8(wide(0xEEB7, 0x0A00)));
}

test "unclaimed: VCMP space, SBZ bits of the immediate, D16+, bit 4, arith space, 16-bit" {
    try std.testing.expect(fp_unary.group.decode(wide(0xEEB4, 0x0A40)) == null);
    try std.testing.expect(fp_unary.group.decode(wide(0xEEB7, 0x0A20)) == null);
    try std.testing.expect(fp_unary.group.decode(wide(0xEEB7, 0x0A80)) == null);
    try std.testing.expect(fp_unary.group.decode(wide(0xEEF0, 0x0B41)) == null);
    try std.testing.expect(fp_unary.group.decode(wide(0xEEB0, 0x0B61)) == null);
    try std.testing.expect(fp_unary.group.decode(wide(0xEEB0, 0x0A50)) == null);
    try std.testing.expect(fp_unary.group.decode(wide(0xEE30, 0x0A81)) == null);
    try std.testing.expect(fp_unary.group.decode(.{ .address = 0, .hw1 = 0xEEB0, .hw2 = 0, .size = 2 }) == null);
}

test "vabs.f16, vneg.f16 and vsqrt.f16 read the low half and zero the top" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0xFFFF_BC00);
    try run(&cpu, 0xEEB0, 0x09E0);
    try std.testing.expectEqual(@as(u32, 0x3C00), cpu.fp.bank.readS(0));
    cpu.fp.bank.writeS(3, 0x1234_3C00);
    try run(&cpu, 0xEEB1, 0x1961);
    try std.testing.expectEqual(@as(u32, 0xBC00), cpu.fp.bank.readS(2));
    cpu.fp.bank.writeS(5, 0x4400);
    try run(&cpu, 0xEEB1, 0x29E2);
    try std.testing.expectEqual(@as(u32, 0x4000), cpu.fp.bank.readS(4));
}

test "vmov.f16 s6, #1.0 expands to 0x3C00" {
    var cpu = fresh();
    cpu.fp.bank.writeS(6, 0xFFFF_FFFF);
    try run(&cpu, 0xEEB7, 0x3900);
    try std.testing.expectEqual(@as(u32, 0x3C00), cpu.fp.bank.readS(6));
}

test "vmov (register) has no half form" {
    try std.testing.expect(fp_unary.group.decode(wide(0xEEB0, 0x0960)) == null);
}
