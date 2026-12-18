//! Per-core FPU precision gate for instruction decoding.
//!
//! Keeps `ops/table.zig` group membership untouched while filtering out scalar
//! double-precision, scalar half-precision (`FEAT_FP16`), Armv8.1-M system
//! register transfers, or all floating-point encodings on cores whose `Profile`
//! does not implement them. Rejected encodings fall through `decode.decodeFor`
//! as null and take UsageFault UNDEFINSTR via `decode.refused`.
const std = @import("std");

const fp_mem = @import("../ops/fp/mem.zig");
const fp_system = @import("../ops/fp/system.zig");
const Instr = @import("../instr.zig").Instr;
const profile = @import("../profile.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

const coproc_half: u4 = 0b1001;
const coproc_single: u4 = 0b1010;
const coproc_double: u4 = 0b1011;

pub fn allows(core: profile.Profile, group_name: []const u8, instr: Instr) bool {
    if (core.fpu == .double and core.fp16 and core.v8_1m and core.hasMveFloat()) return true;
    if (!core.hasMveFloat() and isMveFloatGroup(group_name)) return false;
    if (isSystemTransfer(instr) and std.mem.eql(u8, group_name, "fp_system")) {
        return allowsSystemTransfer(core, instr);
    }
    if (isSystemMem(instr) and std.mem.eql(u8, group_name, "fp_mem")) {
        return allowsSystemMem(core, instr);
    }
    return switch (core.fpu) {
        .double => core.fp16 or !usesScalarHalf(group_name, instr),
        .none => allowsNoFpu(core.mve, group_name, instr),
        .single => allowsSingleFpu(core, group_name, instr),
    };
}

fn isSystemTransfer(instr: Instr) bool {
    return instr.size == 4 and instr.hw2 & 0x0FFF == fp_system.encodings.transfer_hw2;
}

fn allowsSystemTransfer(core: profile.Profile, instr: Instr) bool {
    const has_fp_or_mve = core.fpu != .none or core.mve;
    const enc = fp_system.encodings;
    return switch (instr.hw1) {
        enc.vmrs, enc.vmsr => has_fp_or_mve,
        enc.vmrs_vpr, enc.vmsr_vpr, enc.vmrs_p0, enc.vmsr_p0 => core.v8_1m and core.mve,
        enc.vmrs_nzcvqc,
        enc.vmsr_nzcvqc,
        enc.vmrs_fpcxt_ns,
        enc.vmsr_fpcxt_ns,
        enc.vmrs_fpcxt_s,
        enc.vmsr_fpcxt_s,
        => core.v8_1m and has_fp_or_mve,
        else => has_fp_or_mve,
    };
}

fn isSystemMem(instr: Instr) bool {
    return instr.size == 4 and instr.hw1 & 0xFE00 == 0xEC00 and instr.hw2 & 0x0F80 == 0x0F80;
}

fn allowsSystemMem(core: profile.Profile, instr: Instr) bool {
    if (!core.v8_1m) return false;
    if (core.fpu == .none and !core.mve) return false;
    const b = fp_mem.systemBits(instr);
    const reg: u4 = @as(u4, b.regh) << 3 | b.regl;
    if (reg == 12 or reg == 13) return core.mve;
    return true;
}

fn coproc(instr: Instr) u4 {
    return @intCast((instr.hw2 >> 8) & 0xF);
}

fn isMveFloatGroup(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "mve_float") or std.mem.eql(u8, name, "mve_vcmp_fp");
}

fn isScalarDpGroup(name: []const u8) bool {
    return std.mem.eql(u8, name, "fp_arith") or
        std.mem.eql(u8, name, "fp_unary") or
        std.mem.eql(u8, name, "fp_directed");
}

fn isContextOrTransferGroup(name: []const u8) bool {
    return std.mem.eql(u8, name, "fp_move") or
        std.mem.eql(u8, name, "fp_mem") or
        std.mem.eql(u8, name, "vscclrm") or
        std.mem.eql(u8, name, "vlldm_vlstm") or
        std.mem.eql(u8, name, "vlldm_vlstm_t2");
}

fn isHalfMem(instr: Instr) bool {
    return instr.hw2 & 0x0F80 != 0x0F80 and coproc(instr) == coproc_half;
}

fn isHalfMove(instr: Instr) bool {
    return instr.hw1 & 0xFFE0 == 0xEE00 and coproc(instr) == coproc_half;
}

fn allowsNoFpu(mve: bool, name: []const u8, instr: Instr) bool {
    if (isScalarDpGroup(name) or
        std.mem.eql(u8, name, "fp_convert") or
        std.mem.eql(u8, name, "fp_system") or
        isMveFloatGroup(name)) return false;
    if (!isContextOrTransferGroup(name)) return true;
    if (!mve) return false;
    if (std.mem.eql(u8, name, "fp_move")) return !isHalfMove(instr);
    if (std.mem.eql(u8, name, "fp_mem")) return !isHalfMem(instr);
    return true;
}

fn allowsSingleFpu(core: profile.Profile, name: []const u8, instr: Instr) bool {
    const cp = coproc(instr);
    if (isScalarDpGroup(name)) return cp == coproc_single or (core.fp16 and cp == coproc_half);
    if (std.mem.eql(u8, name, "fp_convert")) return cp == coproc_single and (instr.hw1 & 0xF) != 0b0111;
    if (std.mem.eql(u8, name, "fp_system")) return allowsSingleSystem(core.fp16, cp);
    if (std.mem.eql(u8, name, "fp_move")) return core.fp16 or !isHalfMove(instr);
    if (std.mem.eql(u8, name, "fp_mem")) return core.fp16 or !isHalfMem(instr);
    return true;
}

fn allowsSingleSystem(fp16: bool, cp: u4) bool {
    if (cp == coproc_double) return false;
    return fp16 or cp != coproc_half;
}

fn usesScalarHalf(name: []const u8, instr: Instr) bool {
    if (isScalarDpGroup(name)) return coproc(instr) == coproc_half;
    if (std.mem.eql(u8, name, "fp_move")) return isHalfMove(instr);
    if (std.mem.eql(u8, name, "fp_mem")) return isHalfMem(instr);
    if (std.mem.eql(u8, name, "fp_system")) return coproc(instr) == coproc_half;
    return false;
}

const decode = chip_root.core.cpu.decode;

const test_Instr = chip_root.core.cpu.instr.Instr;

const memmap = chip_root.core.memmap;

const test_Profile = decode.profile.Profile;

const usage_handler: u32 = fixture.base + 0x1C0;

const usgfaultena: u32 = 1 << 18;

const undefinstr_bit: u32 = 1 << 16;

// Single-precision encodings (valid on .single and .double, refused on .none).
const vadd_f32 = [2]u16{ 0xEE30, 0x0A00 };

// VADD.F32 S0, S0, S0
const vsqrt_f32 = [2]u16{ 0xEEB1, 0x0AC0 };

// VSQRT.F32 S0, S0
const vcmp_f32 = [2]u16{ 0xEEB4, 0x0A40 };

// VCMP.F32 S0, S0
const vcvt_s32_f32 = [2]u16{ 0xEEBD, 0x0AC0 };

// VCVT.S32.F32 S0, S0
const vcvtb_f32_f16 = [2]u16{ 0xEEB2, 0x0A40 };

// VCVTB.F32.F16 S0, S0
const vpush_d8 = [2]u16{ 0xED2D, 0x8B02 };

// VPUSH {D8}
const vmov_d0_r0_r1 = [2]u16{ 0xEC41, 0x0B10 };

// VMOV D0, R0, R1

// Double-precision and FEAT_FP16 scalar encodings (valid on .double, refused on .single and .none).
const vadd_f64 = [2]u16{ 0xEE30, 0x0B00 };

// VADD.F64 D0, D0, D0
const vsqrt_f64 = [2]u16{ 0xEEB1, 0x0BC0 };

// VSQRT.F64 D0, D0
const vcmp_f64 = [2]u16{ 0xEEB4, 0x0B40 };

// VCMP.F64 D0, D0
const vcvt_f64_f32 = [2]u16{ 0xEEB7, 0x0AC0 };

// VCVT.F64.F32 D0, S0
const vcvt_f32_f64 = [2]u16{ 0xEEB7, 0x0BC0 };

// VCVT.F32.F64 S0, D0
const vcvt_s32_f64 = [2]u16{ 0xEEBD, 0x0BC0 };

// VCVT.S32.F64 S0, D0
const vrinta_f64 = [2]u16{ 0xFEB8, 0x0B40 };

// VRINTA.F64 D0, D0
const vadd_f16 = [2]u16{ 0xEE30, 0x0900 };

// VADD.F16 S0, S0, S0
const vmov_f16 = [2]u16{ 0xEE00, 0x0910 };

// VMOV.F16 S0, R0
const vldr_16 = [2]u16{ 0xED90, 0x0900 };

// VLDR.16 S0, [R0]

fn wide(hw: [2]u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = hw[0], .hw2 = hw[1], .size = 4 };
}

test "single-precision profile accepts FPv5-SP encodings and rejects fp64 and scalar fp16" {
    const allowed_sp = [_][2]u16{
        vadd_f32, vsqrt_f32, vcmp_f32, vcvt_s32_f32, vcvtb_f32_f16, vpush_d8, vmov_d0_r0_r1,
    };
    for (allowed_sp) |hw| {
        try std.testing.expect(decode.decodeFor(test_Profile.m33, wide(hw)) != null);
        try std.testing.expect(!decode.refused(test_Profile.m33, wide(hw)));
    }

    const rejected_sp = [_][2]u16{
        vadd_f64,     vsqrt_f64,  vcmp_f64, vcvt_f64_f32, vcvt_f32_f64,
        vcvt_s32_f64, vrinta_f64, vadd_f16, vmov_f16,     vldr_16,
    };
    for (rejected_sp) |hw| {
        try std.testing.expect(decode.decodeFor(test_Profile.m85, wide(hw)) != null);
        try std.testing.expect(decode.decodeFor(test_Profile.m33, wide(hw)) == null);
        try std.testing.expect(decode.refused(test_Profile.m33, wide(hw)));
    }
}

test "no-FPU profile rejects all scalar FP encodings" {
    const no_fpu: test_Profile = .{ .v8_1m = false, .mve = false, .lob = false, .fpu = .none };
    const all_fp = [_][2]u16{
        vadd_f32, vsqrt_f32, vcmp_f32, vcvt_s32_f32, vpush_d8, vmov_d0_r0_r1, vadd_f64, vadd_f16,
    };
    for (all_fp) |hw| {
        try std.testing.expect(decode.decodeFor(no_fpu, wide(hw)) == null);
        try std.testing.expect(decode.refused(no_fpu, wide(hw)));
    }
}

test "M33 executing VADD.F64 or VCVT.F64.F32 takes UsageFault.UNDEFINSTR" {
    for ([_][2]u16{ vadd_f64, vcvt_f64_f32, vadd_f16 }) |hw| {
        var ram: fixture.Ram = .{};
        ram.putWord(fixture.base + 6 * 4, usage_handler | 1);
        ram.putWord(memmap.scb.shcsr, usgfaultena);
        ram.putHalf(fixture.code, hw[0]);
        ram.putHalf(fixture.code + 2, hw[1]);
        var cpu = try fixture.boot(&ram);
        cpu.profile = test_Profile.m33;
        cpu.fp.cpacr = 0x00F0_0000;
        try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
        try std.testing.expectEqual(usage_handler, cpu.regs.pc);
        try std.testing.expectEqual(undefinstr_bit, ram.word(memmap.scb.cfsr));
    }
}

test "FP16 scalar and MVE-I + FPU combinations decode independently" {
    const hx_sp_fp16: test_Profile = .{
        .v8_1m = true,
        .mve = false,
        .mve_fp = false,
        .lob = true,
        .pacbti = false,
        .fpu = .single,
        .fp16 = true,
    };
    for ([_][2]u16{ vadd_f16, vmov_f16, vldr_16, vadd_f32 }) |hw| {
        try std.testing.expect(decode.decodeFor(hx_sp_fp16, wide(hw)) != null);
    }
    try std.testing.expect(decode.decodeFor(hx_sp_fp16, wide(vadd_f64)) == null);
    for ([_][2]u16{ vadd_f16, vmov_f16, vldr_16 }) |hw| {
        try std.testing.expect(decode.decodeFor(test_Profile.m33, wide(hw)) == null);
    }

    const dp_mve_i: test_Profile = .{
        .v8_1m = true,
        .mve = true,
        .mve_fp = false,
        .lob = true,
        .pacbti = false,
        .fpu = .double,
        .fp16 = true,
    };
    const mve_fadd_f32 = [2]u16{ 0xEF00, 0x0D40 }; // VADD.F32 Q0, Q0, Q0
    const mve_vadd_i32 = [2]u16{ 0xEF22, 0x0844 }; // VADD.I32 Q0, Q1, Q2
    try std.testing.expect(decode.decodeFor(dp_mve_i, wide(vadd_f64)) != null);
    try std.testing.expect(decode.decodeFor(dp_mve_i, wide(mve_vadd_i32)) != null);
    try std.testing.expect(decode.decodeFor(dp_mve_i, wide(mve_fadd_f32)) == null);
    try std.testing.expect(decode.decodeFor(test_Profile.m55, wide(mve_fadd_f32)) != null);
}

test "VMRS/VMSR and VLDR sysreg transfers gate VPR/P0 on MVE and v8.1-M extensions on v8_1m" {
    const no_fpu_v81m: test_Profile = .{
        .v8_1m = true,
        .mve = false,
        .mve_fp = false,
        .lob = true,
        .fpu = .none,
        .fp16 = false,
    };
    const mve_i: test_Profile = .{
        .v8_1m = true,
        .mve = true,
        .mve_fp = false,
        .lob = true,
        .fpu = .none,
        .fp16 = false,
    };
    const m55_no_mve_dp: test_Profile = .{ .v8_1m = true, .mve = false, .mve_fp = false, .lob = true, .fpu = .double };
    const m55_no_mve_sp: test_Profile = .{ .v8_1m = true, .mve = false, .mve_fp = false, .lob = true, .fpu = .single };

    const fpscr_ops = [_][2]u16{ .{ 0xEEF1, 0x0A10 }, .{ 0xEEE1, 0x0A10 } };
    const vpr_p0_ops = [_][2]u16{
        .{ 0xEEFC, 0x0A10 }, .{ 0xEEEC, 0x0A10 },
        .{ 0xEEFD, 0x0A10 }, .{ 0xEEED, 0x0A10 },
    };
    const v81_fp_ops = [_][2]u16{
        .{ 0xEEF2, 0x0A10 }, .{ 0xEEE2, 0x0A10 },
        .{ 0xEEFE, 0x0A10 }, .{ 0xEEEE, 0x0A10 },
        .{ 0xEEFF, 0x0A10 }, .{ 0xEEEF, 0x0A10 },
    };
    const vldr_fpscr = [2]u16{ 0xED90, 0x1F80 };
    const vldr_vpr = [2]u16{ 0xEDD0, 0x4F80 };

    for (fpscr_ops) |hw| {
        try std.testing.expect(decode.decodeFor(test_Profile.m33, wide(hw)) != null);
        try std.testing.expect(decode.decodeFor(mve_i, wide(hw)) != null);
        try std.testing.expect(decode.refused(no_fpu_v81m, wide(hw)));
    }
    for (vpr_p0_ops) |hw| {
        try std.testing.expect(decode.refused(test_Profile.m33, wide(hw)));
        try std.testing.expect(decode.refused(m55_no_mve_sp, wide(hw)));
        try std.testing.expect(decode.refused(m55_no_mve_dp, wide(hw)));
        try std.testing.expect(decode.refused(no_fpu_v81m, wide(hw)));
        try std.testing.expect(decode.decodeFor(mve_i, wide(hw)) != null);
        try std.testing.expect(decode.decodeFor(test_Profile.m55, wide(hw)) != null);
    }
    for (v81_fp_ops) |hw| {
        try std.testing.expect(decode.refused(test_Profile.m33, wide(hw)));
        try std.testing.expect(decode.refused(no_fpu_v81m, wide(hw)));
        try std.testing.expect(decode.decodeFor(m55_no_mve_sp, wide(hw)) != null);
        try std.testing.expect(decode.decodeFor(m55_no_mve_dp, wide(hw)) != null);
        try std.testing.expect(decode.decodeFor(mve_i, wide(hw)) != null);
    }
    try std.testing.expect(decode.refused(test_Profile.m33, wide(vldr_fpscr)));
    try std.testing.expect(decode.refused(test_Profile.m33, wide(vldr_vpr)));
    try std.testing.expect(decode.refused(m55_no_mve_dp, wide(vldr_vpr)));
    try std.testing.expect(decode.refused(no_fpu_v81m, wide(vldr_fpscr)));
    try std.testing.expect(decode.decodeFor(m55_no_mve_dp, wide(vldr_fpscr)) != null);
    try std.testing.expect(decode.decodeFor(mve_i, wide(vldr_vpr)) != null);
}

test "M33 and M55-without-MVE take UsageFault.UNDEFINSTR on VMRS VPR or FPSCR_nzcvqc" {
    const m55_no_mve: test_Profile = .{ .v8_1m = true, .mve = false, .mve_fp = false, .lob = true, .fpu = .double };
    const cases = [_]struct { profile: test_Profile, hw: [2]u16 }{
        .{ .profile = test_Profile.m33, .hw = .{ 0xEEFC, 0x0A10 } },
        .{ .profile = test_Profile.m33, .hw = .{ 0xEEF2, 0x0A10 } },
        .{ .profile = m55_no_mve, .hw = .{ 0xEEFC, 0x0A10 } },
        .{ .profile = m55_no_mve, .hw = .{ 0xEEFD, 0x0A10 } },
    };
    for (cases) |c| {
        var ram: fixture.Ram = .{};
        ram.putWord(fixture.base + 6 * 4, usage_handler | 1);
        ram.putWord(memmap.scb.shcsr, usgfaultena);
        ram.putHalf(fixture.code, c.hw[0]);
        ram.putHalf(fixture.code + 2, c.hw[1]);
        var cpu = try fixture.boot(&ram);
        cpu.profile = c.profile;
        cpu.fp.cpacr = 0x00F0_0000;
        try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
        try std.testing.expectEqual(usage_handler, cpu.regs.pc);
        try std.testing.expectEqual(undefinstr_bit, ram.word(memmap.scb.cfsr));
    }
}

test {
    _ = fp_mem;
    _ = fp_system;
}
