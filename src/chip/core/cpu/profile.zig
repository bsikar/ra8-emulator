//! Which instruction groups a core implements (RA8EMU-233).
//!
//! Models Cortex-M85 (Armv8.1-M + MVE + LOB + PACBTI + DP FPU), Cortex-M55
//! (Armv8.1-M + configurable MVE/FPU/LOB without PACBTI), and Cortex-M33
//! (Armv8.0-M Mainline with DSP and optional FPv5-SP).
const std = @import("std");

const id_regs = @import("../../periph/id_regs.zig");

const chip_root = @import("../../root.zig");
const fixture = @import("exception/test_ram.zig");

/// What a decode group needs from the core before it may claim an encoding.
pub const Feature = enum {
    /// Armv8-M Mainline with DSP and the FP extension.
    base,
    /// The Armv8.1-M Mainline additions outside MVE, LOB, and PACBTI:
    /// CSEL and its family, CLRM, VSCCLRM.
    v8_1m,
    /// The M-profile Vector Extension, and the scalar long shifts that come
    /// with it (ASRL, LSLL, LSRL, UQSHLL, ...).
    mve,
    /// The low-overhead loop and branch instructions: WLS, DLS, LE, LCTP.
    lob,
    /// Pointer Authentication and Branch Target Identification (Armv8.1-M
    /// PACBTI extension: Cortex-M85, absent on Cortex-M55 and Cortex-M33).
    pacbti,
};

/// The floating-point unit a core implements.
pub const Fpu = enum {
    none,
    /// FPv5 single precision, as a Cortex-M33 carries it (or half+single when `fp16`).
    single,
    /// FPv5 single and double precision, as a Cortex-M85 or Cortex-M55 carries it.
    double,
};

pub const Profile = struct {
    v8_1m: bool,
    mve: bool,
    lob: bool,
    pacbti: bool = false,
    mve_fp: bool = true,
    fpu: Fpu = .double,
    fp16: bool = true,
    cache: bool = true,
    dwt_comparators: u4 = 8,
    prio_bits: u4 = 4,
    irq_lines: u16 = 96,
    init_vtor: ?u32 = null,

    /// Cortex-M85: Armv8.1-M Mainline with MVE, LOB, PACBTI, and DP FPU.
    pub const m85: Profile = .{
        .v8_1m = true,
        .mve = true,
        .lob = true,
        .pacbti = true,
        .mve_fp = true,
        .fpu = .double,
        .fp16 = true,
        .cache = true,
        .dwt_comparators = 8,
    };
    /// Cortex-M55: Armv8.1-M Mainline with MVE/LOB/FP and no PACBTI.
    pub const m55: Profile = .{
        .v8_1m = true,
        .mve = true,
        .lob = true,
        .pacbti = false,
        .mve_fp = true,
        .fpu = .double,
        .fp16 = true,
        .cache = true,
        .dwt_comparators = 4,
    };
    /// Cortex-M33: Armv8.0-M Mainline, DSP, FPv5-SP.
    pub const m33: Profile = .{
        .v8_1m = false,
        .mve = false,
        .lob = false,
        .pacbti = false,
        .mve_fp = false,
        .fpu = .single,
        .fp16 = false,
        .cache = false,
        .dwt_comparators = 4,
    };

    pub fn has(self: Profile, feature: Feature) bool {
        return switch (feature) {
            .base => true,
            .v8_1m => self.v8_1m,
            .mve => self.mve,
            .lob => self.lob,
            .pacbti => self.pacbti,
        };
    }

    pub fn hasMveFloat(self: Profile) bool {
        return self.mve and self.mve_fp and self.fpu != .none;
    }

    pub fn idBank(self: Profile, security: bool, fpb_code: u5) id_regs.Bank {
        const fpu_kind: id_regs.FpuKind = switch (self.fpu) {
            .none => .none,
            .single => .single,
            .double => .double,
        };
        return id_regs.Bank.fromConfig(.{
            .v8_1m = self.v8_1m,
            .mve = self.mve,
            .mve_fp = self.hasMveFloat(),
            .lob = self.lob,
            .pacbti = self.pacbti,
            .fpu = fpu_kind,
            .fp16 = self.fp16,
            .security = security,
            .halting_debug = self.dwt_comparators > 0 or fpb_code > 0,
            .tcm = self.v8_1m,
            .cache_maint = self.v8_1m and self.cache,
        });
    }

    /// Mask of implemented priority bits in an 8-bit priority byte.
    pub fn prioMask(self: Profile) u8 {
        if (self.prio_bits == 0) return 0;
        if (self.prio_bits >= 8) return 0xFF;
        return @as(u8, 0xFF) << @intCast(8 - @as(u5, self.prio_bits));
    }
};

const decode = chip_root.core.cpu.decode;

const test_Profile = decode.profile.Profile;

const Instr = chip_root.core.cpu.instr.Instr;

const memmap = chip_root.core.memmap;

const usage_handler: u32 = fixture.base + 0x1C0;

const usgfaultena: u32 = 1 << 18;

const undefinstr_bit: u32 = 1 << 16;

/// One Armv8.1-M encoding from each group the M33 lacks.
const vadd_i32 = [2]u16{ 0xEF22, 0x0844 };

const le_back = [2]u16{ 0xF00F, 0xC007 };

const lsll = [2]u16{ 0xEA52, 0x134F };

const armv8_1m_only = [_][2]u16{ vadd_i32, le_back, lsll };

fn wide(hw: [2]u16) Instr {
    return .{ .address = fixture.code, .hw1 = hw[0], .hw2 = hw[1], .size = 4 };
}

test "the M85 profile has every feature and the M33 profile none of the Armv8.1-M ones" {
    for (std.enums.values(decode.profile.Feature)) |feature| {
        try std.testing.expect(test_Profile.m85.has(feature));
    }
    try std.testing.expect(test_Profile.m33.has(.base));
    try std.testing.expect(!test_Profile.m33.has(.v8_1m));
    try std.testing.expect(!test_Profile.m33.has(.mve));
    try std.testing.expect(!test_Profile.m33.has(.lob));
}

test "the M85 decodes an MVE op, an LE and an LSLL, and the M33 refuses each" {
    for (armv8_1m_only) |hw| {
        try std.testing.expect(decode.decodeFor(test_Profile.m85, wide(hw)) != null);
        try std.testing.expect(decode.decodeFor(test_Profile.m33, wide(hw)) == null);
        try std.testing.expect(decode.refused(test_Profile.m33, wide(hw)));
        try std.testing.expect(!decode.refused(test_Profile.m85, wide(hw)));
    }
}

test "both profiles decode an Armv8.0-M encoding alike" {
    const nop_w = wide(.{ 0xF3AF, 0x8000 });
    try std.testing.expectEqualStrings(
        decode.decodeFor(test_Profile.m85, nop_w).?.group,
        decode.decodeFor(test_Profile.m33, nop_w).?.group,
    );
    try std.testing.expect(!decode.refused(test_Profile.m33, nop_w));
}

test "an encoding no profile decodes is not a refusal" {
    try std.testing.expect(!decode.refused(test_Profile.m33, .{ .address = 0, .hw1 = 0xDE00, .size = 2 }));
}

test "the decode cache keeps to the profile it is asked for" {
    var cache: decode.cache.DecodeCache = .{};
    try std.testing.expect(cache.findFor(test_Profile.m33, wide(lsll)) == null);
    try std.testing.expect(cache.findFor(test_Profile.m85, wide(lsll)) != null);
}

fn stepOn(core: test_Profile, hw: [2]u16, ram: *fixture.Ram) !chip_root.core.cpu.cpu.Cpu {
    ram.putWord(fixture.base + 6 * 4, usage_handler | 1);
    ram.putWord(memmap.scb.shcsr, usgfaultena);
    ram.putHalf(fixture.code, hw[0]);
    ram.putHalf(fixture.code + 2, hw[1]);
    var cpu = try fixture.boot(ram);
    cpu.profile = core;
    return cpu;
}

test "on the M33 profile each Armv8.1-M encoding takes UsageFault UNDEFINSTR" {
    for (armv8_1m_only) |hw| {
        var ram: fixture.Ram = .{};
        var cpu = try stepOn(test_Profile.m33, hw, &ram);
        try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
        try std.testing.expectEqual(usage_handler, cpu.regs.pc);
        try std.testing.expectEqual(@as(u32, 6), cpu.regs.xpsr & 0x1FF);
        try std.testing.expectEqual(undefinstr_bit, ram.word(memmap.scb.cfsr));
        // The refused instruction is the stacked return address.
        try std.testing.expectEqual(fixture.code, ram.word(cpu.regs.sp() + 24));
    }
}

test "on the M85 profile the same encodings run" {
    for (armv8_1m_only) |hw| {
        var ram: fixture.Ram = .{};
        var cpu = try stepOn(test_Profile.m85, hw, &ram);
        _ = cpu.step();
        try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr) & undefinstr_bit);
        try std.testing.expect(cpu.regs.pc != usage_handler);
    }
}

test "Profile.m55 enables Armv8.1-M/MVE/LOB while refusing M85-only PACBTI encodings" {
    try std.testing.expect(test_Profile.m55.has(.v8_1m));
    try std.testing.expect(test_Profile.m55.has(.mve));
    try std.testing.expect(test_Profile.m55.has(.lob));
    try std.testing.expect(!test_Profile.m55.has(.pacbti));
    try std.testing.expectEqual(@as(u4, 4), test_Profile.m55.dwt_comparators);

    const csel = [2]u16{ 0xEA50, 0x8102 }; // CSEL R1, R0, R2, EQ
    const clrm = [2]u16{ 0xE89F, 0x000F }; // CLRM {R0-R3}
    for (armv8_1m_only ++ [_][2]u16{ csel, clrm }) |hw| {
        try std.testing.expect(decode.decodeFor(test_Profile.m55, wide(hw)) != null);
    }

    const pac_hint = [2]u16{ 0xF3AF, 0x801D };
    const pacbti_hint = [2]u16{ 0xF3AF, 0x800D };
    const aut_hint = [2]u16{ 0xF3AF, 0x802D };
    const bti_hint = [2]u16{ 0xF3AF, 0x800F };
    for ([_][2]u16{ pac_hint, pacbti_hint, aut_hint, bti_hint }) |hw| {
        try std.testing.expect(decode.decodeFor(test_Profile.m55, wide(hw)) != null);
    }

    const pacg = [2]u16{ 0xFB61, 0xF203 };
    const autg = [2]u16{ 0xFB51, 0x2F03 };
    const bxaut = [2]u16{ 0xFB5C, 0xCF1D };
    const mrs_pac_key = [2]u16{ 0xF3EF, 0x8020 };
    const msr_pac_key = [2]u16{ 0xF380, 0x8820 };
    for ([_][2]u16{ pacg, autg, bxaut, mrs_pac_key, msr_pac_key }) |hw| {
        try std.testing.expect(decode.refused(test_Profile.m55, wide(hw)));
        try std.testing.expect(decode.decodeFor(test_Profile.m85, wide(hw)) != null);
    }

    const mve_i_only: test_Profile = .{
        .v8_1m = true,
        .mve = true,
        .mve_fp = false,
        .lob = true,
        .pacbti = false,
        .fpu = .none,
        .fp16 = false,
    };
    const mve_fadd = [2]u16{ 0xEF00, 0x0D40 };
    try std.testing.expect(decode.decodeFor(mve_i_only, wide(vadd_i32)) != null);
    try std.testing.expect(decode.decodeFor(mve_i_only, wide(lsll)) != null);
    try std.testing.expect(decode.refused(mve_i_only, wide(mve_fadd)));
}
