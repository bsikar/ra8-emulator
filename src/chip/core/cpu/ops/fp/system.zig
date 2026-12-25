//! VCMP and VCMPE (T1 register, T2 against +0.0), single and double
//! precision, and the FPSCR transfers VMRS and VMSR.
//!
//! VCMP{E}: hw1 is 1110 1110 1 D 11 010z and hw2 is Vd 101 sz E 1 M 0 Vm,
//! with z set for the compare with zero, whose M and Vm must be zero. The
//! result goes to FPSCR.NZCV; E makes a quiet NaN signal IOC as well.
//!
//! VMRS: 1110 1110 1111 0001, Rt 1010 0001 0000. Rt = 15 is the
//! APSR_nzcv form, which copies FPSCR.NZCV into the APSR flags. VMSR:
//! 1110 1110 1110 0001, same hw2. The register field (hw1[3:0]) decodes
//! FPSCR (0001) and the Armv8.1-M VPR (1100) and P0 (1101), where P0 moves
//! only VPR[15:0] and a VPR write clears its reserved top byte. FPCXT and
//! FPSCR_nzcvqc forms are decoded; FPCXT access is Secure-only. SP as Rt,
//! and PC for VMSR, stay unclaimed.
const std = @import("std");

const regs = @import("../../regs.zig");

const Cpu = @import("../../cpu.zig").Cpu;
const fpu = @import("../../fpu/all.zig");
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const Format = fpu.format.Format;
const Fpscr = fpu.fpscr.Fpscr;
const fp_regs = @import("regs.zig");

pub const group: op.Group = .{ .name = "fp_system", .decode = decode, .oracle = false };

pub const encodings = struct {
    pub const vmrs: u16 = 0xEEF1;
    pub const vmsr: u16 = 0xEEE1;
    pub const vmrs_vpr: u16 = 0xEEFC;
    pub const vmsr_vpr: u16 = 0xEEEC;
    pub const vmrs_p0: u16 = 0xEEFD;
    pub const vmsr_p0: u16 = 0xEEED;
    pub const vmrs_nzcvqc: u16 = 0xEEF2;
    pub const vmsr_nzcvqc: u16 = 0xEEE2;
    pub const vmrs_fpcxt_ns: u16 = 0xEEFE;
    pub const vmsr_fpcxt_ns: u16 = 0xEEEE;
    pub const vmrs_fpcxt_s: u16 = 0xEEFF;
    pub const vmsr_fpcxt_s: u16 = 0xEEEF;
    /// hw2 of VMRS and VMSR with Rt ([15:12]) masked out.
    pub const transfer_hw2: u16 = 0x0A10;
};

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    if (instr.hw2 & 0x0FFF == encodings.transfer_hw2) return decodeTransfer(instr);
    if (instr.hw1 & 0xFFBE != 0xEEB4) return null;
    const half = instr.hw2 & 0x0F50 == 0x0940;
    if (!half and instr.hw2 & 0x0E50 != 0x0A40) return null;
    const zero = instr.hw1 & 1 == 1;
    if (zero and instr.hw2 & 0x002F != 0) return null;
    const double = !half and instr.hw2 >> 8 & 1 == 1;
    if (!fp_regs.exists(dReg(instr, double), double)) return null;
    if (!zero and !fp_regs.exists(mReg(instr, double), double)) return null;
    return selectCompare(half, double, zero);
}

fn selectCompare(half: bool, double: bool, zero: bool) op.Exec {
    if (half) return if (zero) compareFor(fpu.format.half, true) else compareFor(fpu.format.half, false);
    if (double) return if (zero) compareFor(fpu.format.double, true) else compareFor(fpu.format.double, false);
    return if (zero) compareFor(fpu.format.single, true) else compareFor(fpu.format.single, false);
}

/// True for VMRS/VMSR FPCXT_NS (skips ExecuteFPCheck when FP context is inactive).
pub fn isFpcxtNs(instr: Instr) bool {
    if (instr.size != 4 or instr.hw2 & 0x0FFF != encodings.transfer_hw2) return false;
    return instr.hw1 == encodings.vmrs_fpcxt_ns or instr.hw1 == encodings.vmsr_fpcxt_ns;
}

/// True for Secure-only VMRS/VMSR FPCXT_NS or FPCXT_S transfers.
pub fn isFpcxt(instr: Instr) bool {
    if (instr.size != 4 or instr.hw2 & 0x0FFF != encodings.transfer_hw2) return false;
    return switch (instr.hw1) {
        encodings.vmrs_fpcxt_ns, encodings.vmsr_fpcxt_ns, encodings.vmrs_fpcxt_s, encodings.vmsr_fpcxt_s => true,
        else => false,
    };
}

fn decodeTransfer(instr: Instr) ?op.Exec {
    const rt = instr.hw2 >> 12;
    if (instr.hw1 == encodings.vmrs) return if (rt == 13) null else &vmrs;
    if (instr.hw1 == encodings.vmsr) return if (rt == 13 or rt == 15) null else &vmsr;
    if (rt == 13 or rt == 15) return null;
    return switch (instr.hw1) {
        encodings.vmrs_vpr => &vmrsVpr,
        encodings.vmsr_vpr => &vmsrVpr,
        encodings.vmrs_p0 => &vmrsP0,
        encodings.vmsr_p0 => &vmsrP0,
        encodings.vmrs_nzcvqc => &vmrsNzcvqc,
        encodings.vmsr_nzcvqc => &vmsrNzcvqc,
        encodings.vmrs_fpcxt_ns => &vmrsFpcxtNs,
        encodings.vmsr_fpcxt_ns => &vmsrFpcxtNs,
        encodings.vmrs_fpcxt_s => &vmrsFpcxtS,
        encodings.vmsr_fpcxt_s => &vmsrFpcxtS,
        else => null,
    };
}

fn dReg(instr: Instr, double: bool) u5 {
    return fp_regs.index(@intCast(instr.hw2 >> 12), @intCast(instr.hw1 >> 6 & 1), double);
}

fn mReg(instr: Instr, double: bool) u5 {
    return fp_regs.index(@intCast(instr.hw2 & 0xF), @intCast(instr.hw2 >> 5 & 1), double);
}

/// Writes a compare result into FPSCR.NZCV.
fn setNzcv(fpscr: *Fpscr, nzcv: u4) void {
    fpscr.n = @intCast(nzcv >> 3);
    fpscr.z = @intCast(nzcv >> 2 & 1);
    fpscr.c = @intCast(nzcv >> 1 & 1);
    fpscr.v = @intCast(nzcv & 1);
}

fn compareFor(comptime fmt: Format, comptime zero: bool) op.Exec {
    return struct {
        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            const double = comptime fmt.width() == 64;
            const bank = &cpu.fp.bank;
            const a = fp_regs.read(fmt, bank, dReg(instr, double));
            const b: fmt.Bits() = if (zero) 0 else fp_regs.read(fmt, bank, mReg(instr, double));
            const signal = instr.hw2 >> 7 & 1 == 1;
            setNzcv(&cpu.fp.fpscr, fpu.compare.compare(fmt, a, b, signal, &cpu.fp.fpscr));
        }
    }.exec;
}

fn requireFpOrMve(cpu: *const Cpu) op.Error!void {
    if (cpu.profile.fpu == .none and !cpu.profile.mve) return error.Undefined;
}

fn requireV81mMve(cpu: *const Cpu) op.Error!void {
    if (!cpu.profile.v8_1m or !cpu.profile.mve) return error.Undefined;
}

fn requireV81mFpOrMve(cpu: *const Cpu) op.Error!void {
    if (!cpu.profile.v8_1m or (cpu.profile.fpu == .none and !cpu.profile.mve)) return error.Undefined;
}

fn vmrs(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireFpOrMve(cpu);
    const rt: u4 = @intCast(instr.hw2 >> 12);
    if (rt == 15) {
        cpu.regs.xpsr = (cpu.regs.xpsr & 0x0FFF_FFFF) | cpu.fp.fpscr.apsrNzcv();
        return;
    }
    cpu.regs.set(rt, cpu.fp.fpscr.bits());
}

fn vmsr(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireFpOrMve(cpu);
    cpu.fp.fpscr = Fpscr.fromBits(cpu.regs.get(@intCast(instr.hw2 >> 12)));
}

fn vmrsVpr(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mMve(cpu);
    cpu.regs.set(@intCast(instr.hw2 >> 12), @bitCast(cpu.fp.vpr));
}

fn vmsrVpr(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mMve(cpu);
    var vpr: @TypeOf(cpu.fp.vpr) = @bitCast(cpu.regs.get(@intCast(instr.hw2 >> 12)));
    vpr.reserved = 0;
    cpu.fp.vpr = vpr;
}

fn vmrsP0(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mMve(cpu);
    cpu.regs.set(@intCast(instr.hw2 >> 12), cpu.fp.vpr.p0);
}

fn vmsrP0(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mMve(cpu);
    cpu.fp.vpr.p0 = @truncate(cpu.regs.get(@intCast(instr.hw2 >> 12)));
}

fn vmrsNzcvqc(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mFpOrMve(cpu);
    cpu.regs.set(@intCast(instr.hw2 >> 12), cpu.fp.fpscr.bits() & 0xF800_0000);
}

fn vmsrNzcvqc(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mFpOrMve(cpu);
    const flags = cpu.regs.get(@intCast(instr.hw2 >> 12)) & 0xF800_0000;
    cpu.fp.fpscr = Fpscr.fromBits((cpu.fp.fpscr.bits() & 0x07FF_FFFF) | flags);
}

fn requireSecure(cpu: *const Cpu) op.Error!void {
    if (cpu.banked.current != .secure) return error.Undefined;
}

fn fpInactive(cpu: *const Cpu) bool {
    const control_bits = regs.control_bits;
    return cpu.fp.context.fpccr.aspen == 1 and cpu.regs.control & control_bits.fpca == 0;
}

fn contextPayload(sfpa: u1, fpscr: u32) u32 {
    return (@as(u32, sfpa) << 31) | (fpscr & 0x0FFF_FFFF);
}

fn vmrsFpcxtNs(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mFpOrMve(cpu);
    try requireSecure(cpu);
    const inactive = fpInactive(cpu);
    const control_bits = regs.control_bits;
    const secure_context = cpu.regs.control & control_bits.sfpa != 0;
    const saved = if (inactive)
        contextPayload(0, cpu.fp.context.defaultFpscr().bits())
    else
        contextPayload(@intFromBool(secure_context), cpu.fp.fpscr.bits());
    cpu.regs.set(@intCast(instr.hw2 >> 12), saved);
    if (!inactive and !secure_context) cpu.fp.fpscr = cpu.fp.context.defaultFpscr();
}

fn vmsrFpcxtNs(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mFpOrMve(cpu);
    try requireSecure(cpu);
    // With no FP context active the write is a NOP (DDI0553 VMSR FPCXT_NS).
    if (fpInactive(cpu)) return;
    writeContext(cpu, cpu.regs.get(@intCast(instr.hw2 >> 12)));
}

fn vmrsFpcxtS(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mFpOrMve(cpu);
    try requireSecure(cpu);
    const control_bits = regs.control_bits;
    cpu.regs.set(@intCast(instr.hw2 >> 12), contextPayload(@truncate(cpu.regs.control >> 3), cpu.fp.fpscr.bits()));
    cpu.fp.fpscr = cpu.fp.context.defaultFpscr();
    cpu.regs.control &= ~control_bits.sfpa;
}

fn vmsrFpcxtS(cpu: *Cpu, instr: Instr) op.Error!void {
    try requireV81mFpOrMve(cpu);
    try requireSecure(cpu);
    writeContext(cpu, cpu.regs.get(@intCast(instr.hw2 >> 12)));
}

fn writeContext(cpu: *Cpu, payload: u32) void {
    const control_bits = regs.control_bits;
    const sfpa = @as(u32, @truncate(payload >> 31)) << 3;
    cpu.regs.control = (cpu.regs.control & ~control_bits.sfpa) | sfpa;
    cpu.fp.fpscr = Fpscr.fromBits(payload & 0x0FFF_FFFF);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const fp_system = @This();

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = fp_system.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    return .{ .bus = undefined };
}

fn test_nzcv(cpu: *const test_Cpu) u4 {
    return @intCast(cpu.fp.fpscr.bits() >> 28);
}

test "vcmp.f32 s0, s1: 1.0 < 2.0 sets N" {
    var cpu = fresh();
    cpu.fp.bank.writeS(0, 0x3F80_0000);
    cpu.fp.bank.writeS(1, 0x4000_0000);
    try run(&cpu, 0xEEB4, 0x0A60);
    try std.testing.expectEqual(@as(u4, 0b1000), test_nzcv(&cpu));
}

test "vcmp on a quiet NaN is unordered and quiet; vcmpe signals IOC" {
    var cpu = fresh();
    cpu.fp.bank.writeD(1, 0x7FF8_0000_0000_0000);
    try run(&cpu, 0xEEB4, 0x0B41);
    try std.testing.expectEqual(@as(u4, 0b0011), test_nzcv(&cpu));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.fpscr.ioc);
    try run(&cpu, 0xEEB4, 0x0BC1);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ioc);
}

test "vcmp.f32 s2, #0.0 treats -0.0 as equal; positive is greater" {
    var cpu = fresh();
    cpu.fp.bank.writeS(2, 0x8000_0000);
    try run(&cpu, 0xEEB5, 0x1A40);
    try std.testing.expectEqual(@as(u4, 0b0110), test_nzcv(&cpu));
    cpu.fp.bank.writeS(2, 0x3F80_0000);
    try run(&cpu, 0xEEB5, 0x1A40);
    try std.testing.expectEqual(@as(u4, 0b0010), test_nzcv(&cpu));
}

test "vmrs APSR_nzcv, FPSCR copies only the flags" {
    var cpu = fresh();
    cpu.regs.xpsr = 0x0100_0000;
    fp_system.setNzcv(&cpu.fp.fpscr, 0b1010);
    cpu.fp.fpscr.ioc = 1;
    try run(&cpu, 0xEEF1, 0xFA10);
    try std.testing.expectEqual(@as(u32, 0xA100_0000), cpu.regs.xpsr);
}

test "vmrs r3, FPSCR and vmsr FPSCR, r2 masks reserved bits" {
    var cpu = fresh();
    cpu.regs.set(2, 0xFFFF_FFFF);
    try run(&cpu, 0xEEE1, 0x2A10);
    try std.testing.expectEqual(@as(u32, 0xFFCF_009F), cpu.fp.fpscr.bits());
    try run(&cpu, 0xEEF1, 0x3A10);
    try std.testing.expectEqual(@as(u32, 0xFFCF_009F), cpu.regs.get(3));
}

test "vmsr VPR, r4 clears the reserved byte and vmrs r5, VPR reads it back" {
    var cpu = fresh();
    cpu.regs.set(4, 0xFF34_ABCD);
    try run(&cpu, 0xEEEC, 0x4A10);
    try std.testing.expectEqual(@as(u16, 0xABCD), cpu.fp.vpr.p0);
    try std.testing.expectEqual(@as(u4, 0x4), cpu.fp.vpr.mask01);
    try std.testing.expectEqual(@as(u4, 0x3), cpu.fp.vpr.mask23);
    try run(&cpu, 0xEEFC, 0x5A10);
    try std.testing.expectEqual(@as(u32, 0x0034_ABCD), cpu.regs.get(5));
}

test "vmsr P0, r1 moves only P0 and vmrs r2, P0 zero-extends it" {
    var cpu = fresh();
    cpu.fp.vpr.mask01 = 0x8;
    cpu.regs.set(1, 0xFFFF_00F0);
    try run(&cpu, 0xEEED, 0x1A10);
    try std.testing.expectEqual(@as(u16, 0x00F0), cpu.fp.vpr.p0);
    try std.testing.expectEqual(@as(u4, 0x8), cpu.fp.vpr.mask01);
    try run(&cpu, 0xEEFD, 0x2A10);
    try std.testing.expectEqual(@as(u32, 0x00F0), cpu.regs.get(2));
}

test "FPSCR_nzcvqc transfers only condition and saturation flags" {
    var cpu = fresh();
    cpu.fp.fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0xA5CF_009F);
    try run(&cpu, 0xEEF2, 0x3A10);
    try std.testing.expectEqual(@as(u32, 0xA000_0000), cpu.regs.get(3));
    cpu.regs.set(2, 0x5800_0000);
    try run(&cpu, 0xEEE2, 0x2A10);
    try std.testing.expectEqual(@as(u32, 0x5DCF_009F), cpu.fp.fpscr.bits());
}

test "FPCXT_NS saves and restores active non-secure FP context" {
    var cpu = fresh();
    cpu.regs.control = chip_root.core.cpu.regs.control_bits.fpca;
    cpu.fp.fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0xA5CF_009F);
    try run(&cpu, 0xEEFE, 0x4A10);
    try std.testing.expectEqual(@as(u32, 0x05CF_009F), cpu.regs.get(4));
    try std.testing.expectEqual(cpu.fp.context.defaultFpscr().bits(), cpu.fp.fpscr.bits());
    cpu.regs.set(5, 0xD123_4567);
    try run(&cpu, 0xEEEE, 0x5A10);
    try std.testing.expectEqual(chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0x0123_4567).bits(), cpu.fp.fpscr.bits());
    try std.testing.expect(cpu.regs.control & chip_root.core.cpu.regs.control_bits.sfpa != 0);
}

test "FPCXT_NS inactive: a read returns the NS defaults and a write is a NOP" {
    var cpu = fresh();
    try run(&cpu, 0xEEFE, 0x6A10);
    try std.testing.expectEqual(cpu.fp.context.defaultFpscr().bits() & 0x0FFF_FFFF, cpu.regs.get(6));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control);
    const before = cpu.fp.fpscr.bits();
    cpu.regs.set(7, 0x8000_0000 | 0x0040_0000);
    try run(&cpu, 0xEEEE, 0x7A10);
    try std.testing.expectEqual(before, cpu.fp.fpscr.bits());
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control);
}

test "FPCXT_S saves and restores the Secure FP context" {
    var cpu = fresh();
    cpu.regs.control |= chip_root.core.cpu.regs.control_bits.sfpa;
    cpu.fp.fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0xA5CF_009F);
    try run(&cpu, 0xEEFF, 0x8A10);
    try std.testing.expectEqual(@as(u32, 0x85CF_009F), cpu.regs.get(8));
    try std.testing.expectEqual(cpu.fp.context.defaultFpscr().bits(), cpu.fp.fpscr.bits());
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & chip_root.core.cpu.regs.control_bits.sfpa);
    cpu.regs.set(9, 0xC123_4567);
    try run(&cpu, 0xEEEF, 0x9A10);
    try std.testing.expectEqual(chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0x0123_4567).bits(), cpu.fp.fpscr.bits());
    try std.testing.expect(cpu.regs.control & chip_root.core.cpu.regs.control_bits.sfpa != 0);
}

test "FPCXT payload accesses are undefined from Non-secure state" {
    var cpu = fresh();
    cpu.banked.current = .non_secure;
    const cases = [_]struct { hw1: u16, hw2: u16 }{
        .{ .hw1 = 0xEEFE, .hw2 = 0x0A10 },
        .{ .hw1 = 0xEEEE, .hw2 = 0x0A10 },
        .{ .hw1 = 0xEEFF, .hw2 = 0x0A10 },
        .{ .hw1 = 0xEEEF, .hw2 = 0x0A10 },
    };
    for (cases) |case| {
        const instr = wide(case.hw1, case.hw2);
        const exec = fp_system.group.decode(instr).?;
        try std.testing.expectError(error.Undefined, exec(&cpu, instr));
    }
}

test "VPR and P0 transfers leave SP and PC unclaimed" {
    try std.testing.expect(fp_system.group.decode(wide(0xEEFC, 0xDA10)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEED, 0xFA10)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEFD, 0xFA10)) == null);
}

test "unclaimed: SBZ bits, D16+, SP or PC, other system registers, arith space" {
    try std.testing.expect(fp_system.group.decode(wide(0xEEB5, 0x1A60)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEB5, 0x1A41)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEF4, 0x0B40)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEB4, 0x0B61)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEF1, 0xDA10)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEE1, 0xFA10)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEF3, 0x3A10)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEEF1, 0x3A30)) == null);
    try std.testing.expect(fp_system.group.decode(wide(0xEE30, 0x0A81)) == null);
}

test "vcmp.f16 s0, s1 and vcmp.f16 s0, #0 compare the low halves" {
    var cpu = fresh();
    cpu.fp.bank.writeS(0, 0xFFFF_3C00);
    cpu.fp.bank.writeS(1, 0x0000_4000);
    try run(&cpu, 0xEEB4, 0x0960);
    try std.testing.expectEqual(@as(u4, 0b1000), test_nzcv(&cpu));
    cpu.fp.bank.writeS(0, 0x8000);
    try run(&cpu, 0xEEB5, 0x0940);
    try std.testing.expectEqual(@as(u4, 0b0110), test_nzcv(&cpu));
}

test "vcmpe.f16 with a quiet NaN is unordered and raises IOC" {
    var cpu = fresh();
    cpu.fp.bank.writeS(0, 0x7E00);
    try run(&cpu, 0xEEB4, 0x09E0);
    try std.testing.expectEqual(@as(u4, 0b0011), test_nzcv(&cpu));
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.fpscr.ioc);
}

test "system register transfers return Undefined when core profile lacks feature" {
    const no_fp_v81: chip_root.core.cpu.decode.profile.Profile = .{
        .v8_1m = true,
        .mve = false,
        .mve_fp = false,
        .lob = true,
        .fpu = .none,
        .fp16 = false,
    };
    const m55_no_mve: chip_root.core.cpu.decode.profile.Profile = .{
        .v8_1m = true,
        .mve = false,
        .mve_fp = false,
        .lob = true,
        .fpu = .double,
    };
    var cpu = fresh();
    cpu.profile = no_fp_v81;
    try std.testing.expectError(error.Undefined, run(&cpu, 0xEEF1, 0x0A10));
    try std.testing.expectError(error.Undefined, run(&cpu, 0xEEF2, 0x0A10));
    cpu.profile = m55_no_mve;
    try std.testing.expectError(error.Undefined, run(&cpu, 0xEEFC, 0x0A10));
    try std.testing.expectError(error.Undefined, run(&cpu, 0xEEED, 0x0A10));
    cpu.profile = chip_root.core.cpu.decode.profile.Profile.m33;
    try std.testing.expectError(error.Undefined, run(&cpu, 0xEEFE, 0x0A10));
}

test "VMRS and VMSR accept Rt == LR (r14) for v8.1-M system registers" {
    var cpu = fresh();
    cpu.regs.control |= chip_root.core.cpu.regs.control_bits.fpca;
    cpu.regs.set(14, 0x0012_3456);
    try run(&cpu, 0xEEEC, 0xEA10); // vmsr vpr, lr
    try std.testing.expectEqual(@as(u32, 0x0012_3456), @as(u32, @bitCast(cpu.fp.vpr)));
    cpu.regs.set(14, 0);
    try run(&cpu, 0xEEFC, 0xEA10); // vmrs lr, vpr
    try std.testing.expectEqual(@as(u32, 0x0012_3456), cpu.regs.get(14));
    cpu.regs.set(14, 0xA800_0000);
    try run(&cpu, 0xEEE2, 0xEA10); // vmsr fpscr_nzcvqc, lr
    cpu.regs.set(14, 0);
    try run(&cpu, 0xEEF2, 0xEA10); // vmrs lr, fpscr_nzcvqc
    try std.testing.expectEqual(@as(u32, 0xA800_0000), cpu.regs.get(14));
}

test "FPCXT_NS VMRS/VMSR via table preserves inactive and active NS context and faults NS" {
    var cpu = fresh();
    cpu.fp.context.fpdscr = 0x03C0_0000;
    const vmrs_ns = wide(0xEEFE, 0x0A10);
    const vmsr_ns = wide(0xEEEE, 0x0A10);
    // Inactive: VMRS returns FPDSCR defaults, VMSR is NOP, FPCA stays 0.
    try chip_root.core.cpu.decode.decode(vmrs_ns).?.exec(&cpu, vmrs_ns);
    try std.testing.expectEqual(@as(u32, 0x03C0_0000), cpu.regs.get(0));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & chip_root.core.cpu.regs.control_bits.fpca);
    cpu.regs.set(0, 0x8000_0015);
    try chip_root.core.cpu.decode.decode(vmsr_ns).?.exec(&cpu, vmsr_ns);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & chip_root.core.cpu.regs.control_bits.fpca);
    // Active NS (FPCA=1, SFPA=0): VMRS preserves NS FPSCR and SFPA=0 instead of clobbering via touch().
    cpu.regs.control = chip_root.core.cpu.regs.control_bits.fpca;
    cpu.fp.fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0x0000_0015);
    try chip_root.core.cpu.decode.decode(vmrs_ns).?.exec(&cpu, vmrs_ns);
    try std.testing.expectEqual(@as(u32, 0x0000_0015), cpu.regs.get(0));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & chip_root.core.cpu.regs.control_bits.sfpa);
    // Non-secure: UNDEFINSTR even when CPACR == 0.
    cpu.banked.current = .non_secure;
    cpu.fp.cpacr = 0;
    try std.testing.expectError(error.Undefined, chip_root.core.cpu.decode.decode(vmrs_ns).?.exec(&cpu, vmrs_ns));
}
