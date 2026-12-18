//! The FPv5 three-register data-processing instructions (T1), single and
//! double precision: VMLA, VMLS, VNMLA, VNMLS, VMUL, VNMUL, VADD, VSUB,
//! VDIV, VFMA, VFMS, VFNMA and VFNMS. Each runs the matching pure function
//! from src/chip/core/cpu/fpu/ on the core's register bank and FPSCR.
//!
//! hw1 is 1110 1110 o D oo Vn and hw2 is Vd 101 sz N op M 0 Vm, where o:oo
//! and op pick the operation. Registers are Vx:X in single precision and
//! X:Vx in double, so a double with D, N or M set names D16 or above, which
//! M-profile does not have; those, and the encodings this table leaves
//! empty, stay unclaimed. Half precision (hw2 bits 11-8 1001) uses the
//! single register layout: operands are S[x]<15:0> and the result is
//! written as Zeros(16):result. FZ16 rather than FZ flushes them.
//! The CPACR enable check (NOCP) is not modelled yet.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const fpu = @import("../../fpu/all.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const Format = fpu.format.Format;
const Bank = fpu.bank.Bank;

pub const group: op.Group = .{ .name = "fp_arith", .decode = decode, .oracle = false };

pub const Kind = enum { mla, mls, nmla, nmls, mul, nmul, add, sub, div, fma, fms, fnma, fnms };

/// The operation o:oo (hw1 bits 7, 5, 4) and op (hw2 bit 6) select.
pub fn kindOf(instr: Instr) ?Kind {
    const key: u3 = @intCast((instr.hw1 >> 5 & 0b100) | (instr.hw1 >> 4 & 0b11));
    const neg = instr.hw2 >> 6 & 1 == 1;
    return switch (key) {
        0b000 => if (neg) .mls else .mla,
        0b001 => if (neg) .nmla else .nmls,
        0b010 => if (neg) .nmul else .mul,
        0b011 => if (neg) .sub else .add,
        0b100 => if (neg) null else .div,
        0b101 => if (neg) .fnma else .fnms,
        0b110 => if (neg) .fms else .fma,
        else => null,
    };
}

pub const Fields = struct { d: u5, n: u5, m: u5 };

pub fn fields(instr: Instr, double: bool) Fields {
    const vd: u5 = @intCast(instr.hw2 >> 12 & 0xF);
    const vn: u5 = @intCast(instr.hw1 & 0xF);
    const vm: u5 = @intCast(instr.hw2 & 0xF);
    const d: u5 = @intCast(instr.hw1 >> 6 & 1);
    const n: u5 = @intCast(instr.hw2 >> 7 & 1);
    const m: u5 = @intCast(instr.hw2 >> 5 & 1);
    if (double) return .{ .d = d << 4 | vd, .n = n << 4 | vn, .m = m << 4 | vm };
    return .{ .d = vd << 1 | d, .n = vn << 1 | n, .m = vm << 1 | m };
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & 0xFF00 != 0xEE00) return null;
    const half = instr.hw2 & 0x0F10 == 0x0900;
    if (!half and instr.hw2 & 0x0E10 != 0x0A00) return null;
    const kind = kindOf(instr) orelse return null;
    if (half) return switch (kind) {
        inline else => |k| execFor(k, fpu.format.half),
    };
    const double = instr.hw2 >> 8 & 1 == 1;
    if (double) {
        const f = fields(instr, true);
        if (f.d > 15 or f.n > 15 or f.m > 15) return null;
    }
    return switch (kind) {
        inline else => |k| if (double) execFor(k, fpu.format.double) else execFor(k, fpu.format.single),
    };
}

fn execFor(comptime kind: Kind, comptime fmt: Format) op.Exec {
    return switch (kind) {
        .mla => ternary(fmt, fpu.mac.mla),
        .mls => ternary(fmt, fpu.mac.mls),
        .nmla => ternary(fmt, fpu.mac.nmla),
        .nmls => ternary(fmt, fpu.mac.nmls),
        .fma => ternary(fmt, fpu.fma.vfma),
        .fms => ternary(fmt, fpu.fma.vfms),
        .fnma => ternary(fmt, fpu.fma.vfnma),
        .fnms => ternary(fmt, fpu.fma.vfnms),
        .mul => binary(fmt, fpu.mul.mul),
        .nmul => binary(fmt, fpu.mul.nmul),
        .add => binary(fmt, fpu.add.add),
        .sub => binary(fmt, fpu.add.sub),
        .div => binary(fmt, fpu.div.div),
    };
}

fn binary(comptime fmt: Format, comptime f: anytype) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = fields(instr, comptime fmt.width() == 64);
            const bank = &cpu.fp.bank;
            write(fmt, bank, r.d, f(fmt, read(fmt, bank, r.n), read(fmt, bank, r.m), &cpu.fp.fpscr));
        }
    }.exec;
}

fn ternary(comptime fmt: Format, comptime f: anytype) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const r = fields(instr, comptime fmt.width() == 64);
            const bank = &cpu.fp.bank;
            const result = f(fmt, read(fmt, bank, r.d), read(fmt, bank, r.n), read(fmt, bank, r.m), &cpu.fp.fpscr);
            write(fmt, bank, r.d, result);
        }
    }.exec;
}

fn read(comptime fmt: Format, bank: *const Bank, index: u5) fmt.Bits() {
    if (comptime fmt.width() == 64) return bank.readD(@intCast(index));
    if (comptime fmt.width() == 16) return @truncate(bank.readS(index));
    return bank.readS(index);
}

fn write(comptime fmt: Format, bank: *Bank, index: u5, value: fmt.Bits()) void {
    if (comptime fmt.width() == 64) return bank.writeD(@intCast(index), value);
    bank.writeS(index, value);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const fp_arith = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = fp_arith.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined };
}

test "vadd.f32 s0, s1, s2" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x3F80_0000);
    cpu.fp.bank.writeS(2, 0x4000_0000);
    try run(&cpu, 0xEE30, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0x4040_0000), cpu.fp.bank.readS(0));
}

test "vsub.f64 d2, d3, d4" {
    var cpu = fresh();
    cpu.fp.bank.writeD(3, 0x4014_0000_0000_0000);
    cpu.fp.bank.writeD(4, 0x3FF0_0000_0000_0000);
    try run(&cpu, 0xEE33, 0x2B44);
    try std.testing.expectEqual(@as(u64, 0x4010_0000_0000_0000), cpu.fp.bank.readD(2));
}

test "vmul.f32 s4, s5, s6 and vnmul.f32 s0, s1, s2" {
    var cpu = fresh();
    cpu.fp.bank.writeS(5, 0x4040_0000);
    cpu.fp.bank.writeS(6, 0x4000_0000);
    try run(&cpu, 0xEE22, 0x2A83);
    try std.testing.expectEqual(@as(u32, 0x40C0_0000), cpu.fp.bank.readS(4));
    cpu.fp.bank.writeS(1, 0x4040_0000);
    cpu.fp.bank.writeS(2, 0x4000_0000);
    try run(&cpu, 0xEE20, 0x0AC1);
    try std.testing.expectEqual(@as(u32, 0xC0C0_0000), cpu.fp.bank.readS(0));
}

test "vmla.f32 s0, s1, s2 accumulates into s0" {
    var cpu = fresh();
    cpu.fp.bank.writeS(0, 0x3F80_0000);
    cpu.fp.bank.writeS(1, 0x4000_0000);
    cpu.fp.bank.writeS(2, 0x4040_0000);
    try run(&cpu, 0xEE00, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0x40E0_0000), cpu.fp.bank.readS(0));
}

test "vfma.f64 d1, d2, d3" {
    var cpu = fresh();
    cpu.fp.bank.writeD(1, 0x3FF0_0000_0000_0000);
    cpu.fp.bank.writeD(2, 0x4000_0000_0000_0000);
    cpu.fp.bank.writeD(3, 0x4008_0000_0000_0000);
    try run(&cpu, 0xEEA2, 0x1B03);
    try std.testing.expectEqual(@as(u64, 0x401C_0000_0000_0000), cpu.fp.bank.readD(1));
}

test "vdiv.f64 d0, d1, d2 by zero sets DZC in the core's FPSCR" {
    var cpu = fresh();
    cpu.fp.bank.writeD(1, 0x3FF0_0000_0000_0000);
    try run(&cpu, 0xEE81, 0x0B02);
    try std.testing.expectEqual(@as(u64, 0x7FF0_0000_0000_0000), cpu.fp.bank.readD(0));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.dzc);
}

test "the operation table" {
    try std.testing.expectEqual(fp_arith.Kind.nmla, fp_arith.kindOf(wide(0xEE10, 0x0A40)).?);
    try std.testing.expectEqual(fp_arith.Kind.nmls, fp_arith.kindOf(wide(0xEE10, 0x0A00)).?);
    try std.testing.expectEqual(fp_arith.Kind.fnma, fp_arith.kindOf(wide(0xEE90, 0x0A40)).?);
    try std.testing.expectEqual(fp_arith.Kind.fms, fp_arith.kindOf(wide(0xEEA0, 0x0A40)).?);
}

test "single registers are Vx:X and doubles X:Vx" {
    const f = fp_arith.fields(wide(0xEE70 | 0x5, 0x3AA9), false);
    try std.testing.expectEqual(fp_arith.Fields{ .d = 7, .n = 11, .m = 19 }, f);
}

test "unclaimed: D16+, VDIV with op set, the VMOV/VCVT space, other coprocessors, 16-bit" {
    try std.testing.expect(fp_arith.group.decode(wide(0xEE70, 0x0B00)) == null);
    try std.testing.expect(fp_arith.group.decode(wide(0xEE30, 0x0BA0)) == null);
    try std.testing.expect(fp_arith.group.decode(wide(0xEE80, 0x0A40)) == null);
    try std.testing.expect(fp_arith.group.decode(wide(0xEEB0, 0x0A40)) == null);
    try std.testing.expect(fp_arith.group.decode(wide(0xEE30, 0x0881)) == null);
    try std.testing.expect(fp_arith.group.decode(wide(0xEE30, 0x0A91)) == null);
    try std.testing.expect(fp_arith.group.decode(.{ .address = 0, .hw1 = 0xEE30, .hw2 = 0, .size = 2 }) == null);
}

test "vadd.f16 s0, s1, s2 reads the low halves and zeroes the top" {
    var cpu = fresh();
    cpu.fp.bank.writeS(0, 0xFFFF_FFFF);
    cpu.fp.bank.writeS(1, 0xABCD_3C00);
    cpu.fp.bank.writeS(2, 0x1234_4000);
    try run(&cpu, 0xEE30, 0x0981);
    try std.testing.expectEqual(@as(u32, 0x0000_4200), cpu.fp.bank.readS(0));
}

test "vmul.f16 s4, s5, s6 overflows to infinity with OFC and IXC" {
    var cpu = fresh();
    cpu.fp.bank.writeS(5, 0x7BFF);
    cpu.fp.bank.writeS(6, 0x4000);
    try run(&cpu, 0xEE22, 0x2983);
    try std.testing.expectEqual(@as(u32, 0x7C00), cpu.fp.bank.readS(4));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ofc);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ixc);
}

test "f16 denormals follow FZ16, not FZ" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x0001);
    cpu.fp.bank.writeS(2, 0x0001);
    cpu.fp.fpscr.fz = 1;
    try run(&cpu, 0xEE30, 0x0981);
    try std.testing.expectEqual(@as(u32, 0x0002), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.idc);
    cpu.fp.fpscr.fz16 = 1;
    try run(&cpu, 0xEE30, 0x0981);
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(0));
    // FPUnpack flushes a half denormal under FZ16 without raising IDC.
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.idc);
}

test "f16 leaves the half-precision VMOV (hw2 bit 4 set) unclaimed" {
    try std.testing.expect(fp_arith.group.decode(wide(0xEE00, 0x2990)) == null);
}
