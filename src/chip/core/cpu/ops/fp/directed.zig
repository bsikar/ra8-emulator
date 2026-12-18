//! The FPv5 instructions with the rounding or condition in the encoding,
//! single and double precision: VSEL (on the APSR flags), VMAXNM/VMINNM,
//! VRINTA/N/P/M and VCVTA/N/P/M to S32/U32, plus the conditional VRINTR,
//! VRINTZ and VRINTX, which take FPSCR's mode or round toward zero.
//!
//! hw2 is Vd 101 sz N o M 0 Vm throughout. hw1:
//!   VSEL          1111 1110 0 D cc Vn     (o = 0)
//!   VMAXNM/VMINNM 1111 1110 1 D 00 Vn     (o = min)
//!   VRINTA/N/P/M  1111 1110 1 D 11 10 rm  (N = 0, o = 1)
//!   VCVTA/N/P/M   1111 1110 1 D 11 11 rm  (o = 1, N = signed)
//!   VRINTR/Z      1110 1110 1 D 11 0110   (o = 1, N = toward zero)
//!   VRINTX        1110 1110 1 D 11 0111   (N = 0, o = 1)
//! rm is 00 ties away, 01 nearest, 10 toward +inf, 11 toward -inf. Every
//! form also has an F16 encoding (hw2 bits 11:8 = 1001), which uses the
//! single register numbering, reads S[i]<15:0> and writes Zeros(16):value;
//! VCVT from F16 still writes a full S32/U32 word. D16+ and every other bit
//! pattern stay unclaimed.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const fpu = @import("../../fpu/all.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const Format = fpu.format.Format;
const Rounding = fpu.rounding.Rounding;
const fp_regs = @import("regs.zig");

pub const group: op.Group = .{ .name = "fp_directed", .decode = decode, .oracle = false };

pub const Kind = enum { sel, maxmin, rint_rm, cvt_rm, rint_rz, rint_x };

pub fn kindOf(instr: Instr) ?Kind {
    const n = instr.hw2 >> 7 & 1;
    const o = instr.hw2 >> 6 & 1;
    const h = instr.hw1;
    if (h & 0xFF80 == 0xFE00) return if (o == 0) .sel else null;
    if (h & 0xFFB0 == 0xFE80) return .maxmin;
    if (o == 0) return null;
    if (h & 0xFFBC == 0xFEB8) return if (n == 0) .rint_rm else null;
    if (h & 0xFFBC == 0xFEBC) return .cvt_rm;
    if (h & 0xFFBF == 0xEEB6) return .rint_rz;
    if (h & 0xFFBF == 0xEEB7) return if (n == 0) .rint_x else null;
    return null;
}

/// The rounding hw1 bits 1:0 name for the VRINT and VCVT directed forms.
fn roundingOf(rm: u2) Rounding {
    return switch (rm) {
        0b00 => .ties_away,
        0b01 => .nearest,
        0b10 => .plus_inf,
        0b11 => .minus_inf,
    };
}

pub fn dReg(instr: Instr, double: bool) u5 {
    return fp_regs.index(@intCast(instr.hw2 >> 12), @intCast(instr.hw1 >> 6 & 1), double);
}

pub fn nReg(instr: Instr, double: bool) u5 {
    return fp_regs.index(@intCast(instr.hw1 & 0xF), @intCast(instr.hw2 >> 7 & 1), double);
}

pub fn mReg(instr: Instr, double: bool) u5 {
    return fp_regs.index(@intCast(instr.hw2 & 0xF), @intCast(instr.hw2 >> 5 & 1), double);
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    const half = instr.hw2 & 0x0F10 == 0x0900;
    if (!half and instr.hw2 & 0x0E10 != 0x0A00) return null;
    const kind = kindOf(instr) orelse return null;
    if (half) return switch (kind) {
        inline else => |k| execFor(k, fpu.format.half),
    };
    const double = instr.hw2 >> 8 & 1 == 1;
    const d_double = double and kind != .cvt_rm;
    if (!fp_regs.exists(dReg(instr, d_double), d_double)) return null;
    if (!fp_regs.exists(mReg(instr, double), double)) return null;
    if ((kind == .sel or kind == .maxmin) and !fp_regs.exists(nReg(instr, double), double)) return null;
    return switch (kind) {
        inline else => |k| if (double) execFor(k, fpu.format.double) else execFor(k, fpu.format.single),
    };
}

fn execFor(comptime kind: Kind, comptime fmt: Format) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const double = comptime fmt.width() == 64;
            const bank = &cpu.fp.bank;
            const fpscr = &cpu.fp.fpscr;
            const m = fp_regs.read(fmt, bank, mReg(instr, double));
            const rm: u2 = @intCast(instr.hw1 & 0b11);
            const result: fmt.Bits() = switch (kind) {
                .sel => sel(fmt, cpu, instr, m),
                .maxmin => blk: {
                    const which: fpu.minmax.Which = if (instr.hw2 >> 6 & 1 == 1) .min else .max;
                    break :blk fpu.minmax.num(fmt, fp_regs.read(fmt, bank, nReg(instr, double)), m, which, fpscr);
                },
                .rint_rm => fpu.rint.rint(fmt, m, roundingOf(rm), false, fpscr),
                .rint_rz => blk: {
                    const r: Rounding = if (instr.hw2 >> 7 & 1 == 1) .zero else Rounding.of(fpscr.rmode);
                    break :blk fpu.rint.rint(fmt, m, r, false, fpscr);
                },
                .rint_x => fpu.rint.rint(fmt, m, Rounding.of(fpscr.rmode), true, fpscr),
                .cvt_rm => {
                    const unsigned = instr.hw2 >> 7 & 1 == 0;
                    const word = fpu.to_int.toFixedBy(fmt, m, 0, unsigned, roundingOf(rm), fpscr);
                    fp_regs.write(fpu.format.single, bank, dReg(instr, false), word);
                    return;
                },
            };
            fp_regs.write(fmt, bank, dReg(instr, double), result);
        }
    }.exec;
}

fn sel(comptime fmt: Format, cpu: *Cpu, instr: Instr, m: fmt.Bits()) fmt.Bits() {
    const double = comptime fmt.width() == 64;
    const cond: fpu.select.Cond = @fromBackingInt(@intCast(instr.hw1 >> 4 & 0b11));
    const nzcv: u4 = @intCast(cpu.regs.xpsr >> 28);
    const n = fp_regs.read(fmt, &cpu.fp.bank, nReg(instr, double));
    return fpu.select.select(fmt.Bits(), cond, nzcv, n, m);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const fp_directed = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = fp_directed.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined };
}

test "vseleq.f32 s0, s1, s2 follows the APSR Z flag" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x1111_1111);
    cpu.fp.bank.writeS(2, 0x2222_2222);
    cpu.regs.xpsr = 0x4000_0000;
    try run(&cpu, 0xFE00, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0x1111_1111), cpu.fp.bank.readS(0));
    cpu.regs.xpsr = 0;
    try run(&cpu, 0xFE00, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0x2222_2222), cpu.fp.bank.readS(0));
}

test "vselgt.f64 d0, d1, d2 ignores FPSCR's flags" {
    var cpu = fresh();
    cpu.fp.bank.writeD(1, 0x1111);
    cpu.fp.bank.writeD(2, 0x2222);
    cpu.fp.fpscr.z = 1;
    try run(&cpu, 0xFE31, 0x0B02);
    try std.testing.expectEqual(@as(u64, 0x1111), cpu.fp.bank.readD(0));
}

test "vmaxnm.f32 prefers the number over a quiet NaN; vminnm.f64 picks the lower" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x7FC0_0000);
    cpu.fp.bank.writeS(2, 0x3F80_0000);
    try run(&cpu, 0xFE80, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), cpu.fp.bank.readS(0));
    cpu.fp.bank.writeD(1, 0x4000_0000_0000_0000);
    cpu.fp.bank.writeD(2, 0xBFF0_0000_0000_0000);
    try run(&cpu, 0xFE81, 0x0B42);
    try std.testing.expectEqual(@as(u64, 0xBFF0_0000_0000_0000), cpu.fp.bank.readD(0));
}

test "vrinta and vrintn on 2.5, vrintp and vrintm on 1.1 and -1.1" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x4020_0000);
    try run(&cpu, 0xFEB8, 0x0A60);
    try std.testing.expectEqual(@as(u32, 0x4040_0000), cpu.fp.bank.readS(0));
    try run(&cpu, 0xFEB9, 0x0A60);
    try std.testing.expectEqual(@as(u32, 0x4000_0000), cpu.fp.bank.readS(0));
    cpu.fp.bank.writeD(1, 0x3FF1_9999_9999_999A);
    try run(&cpu, 0xFEBA, 0x0B41);
    try std.testing.expectEqual(@as(u64, 0x4000_0000_0000_0000), cpu.fp.bank.readD(0));
    cpu.fp.bank.writeD(1, 0xBFF1_9999_9999_999A);
    try run(&cpu, 0xFEBB, 0x0B41);
    try std.testing.expectEqual(@as(u64, 0xC000_0000_0000_0000), cpu.fp.bank.readD(0));
}

test "vcvta.s32.f32 rounds ties away; vcvtm.u32.f64 rounds down" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0xC020_0000);
    try run(&cpu, 0xFEBC, 0x0AE0);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFD), cpu.fp.bank.readS(0));
    cpu.fp.bank.writeD(1, 0x4005_9999_9999_999A);
    try run(&cpu, 0xFEBF, 0x0B41);
    try std.testing.expectEqual(@as(u32, 2), cpu.fp.bank.readS(0));
}

test "vrintz and vrintr on -2.7, vrintx raises IXC" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0xC02C_CCCD);
    try run(&cpu, 0xEEB6, 0x0AE0);
    try std.testing.expectEqual(@as(u32, 0xC000_0000), cpu.fp.bank.readS(0));
    try run(&cpu, 0xEEB6, 0x0A60);
    try std.testing.expectEqual(@as(u32, 0xC040_0000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ixc);
    cpu.fp.bank.writeS(1, 0x4020_0000);
    try run(&cpu, 0xEEB7, 0x0A60);
    try std.testing.expectEqual(@as(u32, 0x4000_0000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ixc);
}

test "the rm field" {
    try std.testing.expectEqual(chip_root.core.cpu.fpu.rounding.Rounding.ties_away, fp_directed.roundingOf(0));
    try std.testing.expectEqual(chip_root.core.cpu.fpu.rounding.Rounding.minus_inf, fp_directed.roundingOf(3));
}

test "unclaimed: VSEL with o set, VRINTA with N set, D16+, VCVT.F64.F32" {
    try std.testing.expect(fp_directed.group.decode(wide(0xFE00, 0x0AC1)) == null);
    try std.testing.expect(fp_directed.group.decode(wide(0xFEB8, 0x0AE0)) == null);
    try std.testing.expect(fp_directed.group.decode(wide(0xFE40, 0x0B00)) == null);
    try std.testing.expect(fp_directed.group.decode(wide(0xFE80, 0x0BA0)) == null);
    try std.testing.expect(fp_directed.group.decode(wide(0xEEB7, 0x0AE0)) == null);
    try std.testing.expect(fp_directed.group.decode(wide(0xFEB8, 0x09E0)) == null);
    try std.testing.expect(fp_directed.group.decode(wide(0xFEBC, 0x0BE1)) == null);
}

test "vseleq.f16 s0, s1, s2 takes the low half and zeroes the top" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0xFFFF_3C00);
    cpu.fp.bank.writeS(2, 0xFFFF_4000);
    cpu.regs.xpsr = 0x4000_0000;
    try run(&cpu, 0xFE00, 0x0981);
    try std.testing.expectEqual(@as(u32, 0x3C00), cpu.fp.bank.readS(0));
    cpu.regs.xpsr = 0;
    try run(&cpu, 0xFE00, 0x0981);
    try std.testing.expectEqual(@as(u32, 0x4000), cpu.fp.bank.readS(0));
}

test "vmaxnm.f16 prefers the number over a quiet NaN; vminnm.f16 picks the lower" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x7E00);
    cpu.fp.bank.writeS(2, 0x3C00);
    try run(&cpu, 0xFE80, 0x0981);
    try std.testing.expectEqual(@as(u32, 0x3C00), cpu.fp.bank.readS(0));
    cpu.fp.bank.writeS(1, 0x4000);
    cpu.fp.bank.writeS(2, 0xBC00);
    try run(&cpu, 0xFE80, 0x09C1);
    try std.testing.expectEqual(@as(u32, 0xBC00), cpu.fp.bank.readS(0));
}

test "vrinta.f16 and vrintn.f16 on 2.5" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0x4100);
    try run(&cpu, 0xFEB8, 0x0960);
    try std.testing.expectEqual(@as(u32, 0x4200), cpu.fp.bank.readS(0));
    try run(&cpu, 0xFEB9, 0x0960);
    try std.testing.expectEqual(@as(u32, 0x4000), cpu.fp.bank.readS(0));
}

test "vcvta.s32.f16 writes the whole word" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0xC100);
    try run(&cpu, 0xFEBC, 0x09E0);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFD), cpu.fp.bank.readS(0));
}

test "vrintz.f16 on -2.7, vrintx.f16 on 2.5 raises IXC" {
    var cpu = fresh();
    cpu.fp.bank.writeS(1, 0xC166);
    try run(&cpu, 0xEEB6, 0x09E0);
    try std.testing.expectEqual(@as(u32, 0xC000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ixc);
    cpu.fp.bank.writeS(1, 0x4100);
    try run(&cpu, 0xEEB7, 0x0960);
    try std.testing.expectEqual(@as(u32, 0x4000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ixc);
}
