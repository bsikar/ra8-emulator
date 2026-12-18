//! One core a machine carries, apart from the slot it sits in (RA8EMU-1342).
//!
//! A slot (CPU0, CPU1) says where a core sits in a machine; this says what
//! the core is: the instruction groups it decodes, the CPUID it answers
//! with, whether it has the Armv8-M Security Extension, which FPU and MVE
//! it carries and how many SysTick timers it has. The interpreter, the CPUID
//! window and the debug units read these off the core, never off the slot,
//! so slot 0 can hold a Cortex-M33 as readily as a Cortex-M85.
const std = @import("std");

const cpuid = @import("../../periph/cpuid.zig");
const id_regs = @import("../../periph/id_regs.zig");
const profile = @import("../cpu/profile.zig");

const chip_root = @import("../../root.zig");

pub const scs = @import("scs.zig");

/// The floating-point unit a core carries; the decoder refuses encodings
/// outside the configured precision.
pub const Fpu = profile.Fpu;

/// What an MCU fixes for a Cortex-M85 when it builds it.
pub const M85Options = struct {
    security: bool,
    fpu: Fpu,
    mve: bool = true,
    /// Zero to two. A core with the Security Extension that implements
    /// SysTick has a Secure and a Non-secure one.
    systicks: u2,
    revision: cpuid.Revision = .{},
    scs: scs.ScsConfig = .{},
};

/// What a board/chip fixes for a Cortex-M55 when it builds it.
/// Default revision is r1p1 (Arm TRM 101051_0101_02_en and HX6538 DS);
/// override `revision` (e.g. r0p1 for CMSIS headers) or FP/MVE/SCS options
/// per integration.
pub const M55Options = struct {
    security: bool,
    fpu: Fpu,
    fp16: ?bool = null,
    mve: bool = true,
    mve_fp: ?bool = null,
    lob: bool = true,
    cache: bool = true,
    systicks: u2,
    revision: cpuid.Revision = .{ .variant = 1, .patch = 1 },
    scs: scs.ScsConfig = .{},
};

/// What an MCU fixes for a Cortex-M33 when it builds it.
pub const M33Options = struct {
    security: bool,
    fpu: Fpu,
    /// Zero to two. A core with the Security Extension that implements
    /// SysTick has a Secure and a Non-secure one.
    systicks: u2,
    revision: cpuid.Revision = .{},
    scs: scs.ScsConfig = .{},
};

pub const Core = struct {
    /// The processor, as a report prints it.
    name: []const u8,
    /// The instruction groups the core decodes.
    profile: profile.Profile,
    /// The word CPUID answers with (src/chip/periph/cpuid.zig).
    cpuid: u32,
    /// The Armv8-M Security Extension.
    security: bool,
    fpu: Fpu,
    mve: bool,
    systicks: u2,
    scs: scs.ScsConfig = .{},

    pub fn has(self: Core, feature: profile.Feature) bool {
        return self.profile.has(feature);
    }

    pub fn hasFpu(self: Core) bool {
        return self.fpu != .none;
    }

    pub fn hasPacBti(self: Core) bool {
        return self.profile.pacbti;
    }

    pub fn dwtComparators(self: Core) u4 {
        return self.scs.effectiveDwtFor(self.cpuid);
    }

    pub fn idBank(self: Core) id_regs.Bank {
        return self.profile.idBank(self.security, self.scs.fpb_code);
    }
};

/// A Cortex-M85: Armv8.1-M Mainline with the low-overhead branches, PACBTI,
/// and optional Helium (MVE), part number 0xD23.
pub fn cortexM85(options: M85Options) Core {
    const cpuid_word = cpuid.wordAt(cpuid.partno.cortex_m85, options.revision);
    const has_fpu = options.fpu != .none;
    const decodes: profile.Profile = .{
        .v8_1m = true,
        .mve = options.mve,
        .mve_fp = options.mve and has_fpu,
        .lob = true,
        .pacbti = true,
        .fpu = options.fpu,
        .fp16 = has_fpu,
        .cache = true,
        .dwt_comparators = options.scs.effectiveDwtFor(cpuid_word),
        .prio_bits = options.scs.prio_bits,
        .irq_lines = options.scs.irq_lines,
        .init_vtor = options.scs.init_vtor,
    };
    return .{
        .name = "Cortex-M85",
        .profile = decodes,
        .cpuid = cpuid_word,
        .security = options.security,
        .fpu = options.fpu,
        .mve = options.mve,
        .systicks = options.systicks,
        .scs = options.scs,
    };
}

/// A Cortex-M55: Armv8.1-M Mainline with configurable Helium (MVE), LOB,
/// and floating-point precision, without PACBTI, part number 0xD22.
pub fn cortexM55(options: M55Options) Core {
    const cpuid_word = cpuid.wordAt(cpuid.partno.cortex_m55, options.revision);
    const has_fpu = options.fpu != .none;
    const fp16 = options.fp16 orelse has_fpu;
    const mve_fp = options.mve_fp orelse (options.mve and has_fpu);
    const decodes: profile.Profile = .{
        .v8_1m = true,
        .mve = options.mve,
        .mve_fp = options.mve and has_fpu and mve_fp,
        .lob = options.lob,
        .pacbti = false,
        .fpu = options.fpu,
        .fp16 = has_fpu and fp16,
        .cache = options.cache,
        .dwt_comparators = options.scs.effectiveDwtFor(cpuid_word),
        .prio_bits = options.scs.prio_bits,
        .irq_lines = options.scs.irq_lines,
        .init_vtor = options.scs.init_vtor,
    };
    return .{
        .name = "Cortex-M55",
        .profile = decodes,
        .cpuid = cpuid_word,
        .security = options.security,
        .fpu = options.fpu,
        .mve = options.mve,
        .systicks = options.systicks,
        .scs = options.scs,
    };
}

/// A Cortex-M33: Armv8.0-M Mainline with DSP, part number 0xD21. An
/// Armv8.1-M encoding is UNDEFINED on it.
pub fn cortexM33(options: M33Options) Core {
    const cpuid_word = cpuid.wordAt(cpuid.partno.cortex_m33, options.revision);
    const decodes: profile.Profile = .{
        .v8_1m = false,
        .mve = false,
        .mve_fp = false,
        .lob = false,
        .pacbti = false,
        .fpu = options.fpu,
        .fp16 = false,
        .cache = false,
        .dwt_comparators = options.scs.effectiveDwtFor(cpuid_word),
        .prio_bits = options.scs.prio_bits,
        .irq_lines = options.scs.irq_lines,
        .init_vtor = options.scs.init_vtor,
    };
    return .{
        .name = "Cortex-M33",
        .profile = decodes,
        .cpuid = cpuid_word,
        .security = options.security,
        .fpu = options.fpu,
        .mve = false,
        .systicks = options.systicks,
        .scs = options.scs,
    };
}

const core = @This();

const test_cpuid = chip_root.periph.cpuid;

const test_scs = core.scs;

test "Cortex-M85 carries Armv8.1-M, LOB, configurable MVE and its CPUID revision" {
    const full = core.cortexM85(.{
        .security = true,
        .fpu = .double,
        .mve = true,
        .systicks = 2,
        .revision = .{ .variant = 0, .patch = 2 },
    });
    try std.testing.expectEqualStrings("Cortex-M85", full.name);
    try std.testing.expectEqual(@as(u32, 0x410F_D232), full.cpuid);
    try std.testing.expect(full.has(.v8_1m));
    try std.testing.expect(full.has(.mve));
    try std.testing.expect(full.has(.lob));
    try std.testing.expect(full.security);
    try std.testing.expect(full.hasFpu());
    try std.testing.expectEqual(core.Fpu.double, full.fpu);
    try std.testing.expectEqual(@as(u2, 2), full.systicks);

    const scalar = core.cortexM85(.{
        .security = false,
        .fpu = .none,
        .mve = false,
        .systicks = 1,
    });
    try std.testing.expect(scalar.has(.v8_1m));
    try std.testing.expect(!scalar.has(.mve));
    try std.testing.expect(!scalar.mve);
    try std.testing.expect(scalar.has(.lob));
    try std.testing.expect(!scalar.security);
    try std.testing.expect(!scalar.hasFpu());
    try std.testing.expectEqual(@as(u2, 1), scalar.systicks);
}

test "Cortex-M33 reports 0xD21 and omits Armv8.1-M, MVE and LOB" {
    const m33 = core.cortexM33(.{
        .security = true,
        .fpu = .single,
        .systicks = 2,
        .revision = .{ .variant = 0, .patch = 4 },
    });
    try std.testing.expectEqualStrings("Cortex-M33", m33.name);
    try std.testing.expectEqual(@as(u32, 0x410F_D214), m33.cpuid);
    try std.testing.expectEqual(test_cpuid.partno.cortex_m33, test_cpuid.part(m33.cpuid));
    try std.testing.expect(m33.has(.base));
    try std.testing.expect(!m33.has(.v8_1m));
    try std.testing.expect(!m33.has(.mve));
    try std.testing.expect(!m33.has(.lob));
    try std.testing.expect(!m33.mve);
    try std.testing.expect(m33.hasFpu());
    try std.testing.expectEqual(core.Fpu.single, m33.fpu);
}

test "Cortex-M33 and Cortex-M85 propagate ScsConfig into Core and Profile" {
    const custom = core.cortexM33(.{
        .security = true,
        .fpu = .none,
        .systicks = 1,
        .scs = .{
            .irq_lines = 98,
            .prio_bits = 3,
            .sau_regions = 0,
            .mpu_regions_s = 4,
            .mpu_regions_ns = 0,
            .dwt_comparators = 2,
            .fpb_code = 4,
            .init_vtor = 0x0800_0000,
            .syst_calib = 0x4000_270F,
        },
    });
    try std.testing.expectEqual(core.Fpu.none, custom.profile.fpu);
    try std.testing.expectEqual(@as(u16, 98), custom.profile.irq_lines);
    try std.testing.expectEqual(@as(u4, 3), custom.profile.prio_bits);
    try std.testing.expectEqual(@as(?u32, 0x0800_0000), custom.profile.init_vtor);
    try std.testing.expectEqual(@as(u8, 4), custom.scs.mpu_regions_s);
}

test "cortexM55 builds distinct configurable M55 core without PACBTI" {
    const full = core.cortexM55(.{ .security = true, .fpu = .double, .systicks = 2 });
    try std.testing.expectEqualStrings("Cortex-M55", full.name);
    try std.testing.expectEqual(test_cpuid.partno.cortex_m55, test_cpuid.part(full.cpuid));
    try std.testing.expectEqual(@as(u32, 0x411F_D221), full.cpuid);
    try std.testing.expect(full.has(.v8_1m));
    try std.testing.expect(full.has(.mve));
    try std.testing.expect(full.has(.lob));
    try std.testing.expect(!full.has(.pacbti));
    try std.testing.expect(!full.hasPacBti());
    try std.testing.expect(full.hasFpu());
    try std.testing.expectEqual(@as(u4, 4), full.dwtComparators());
    try std.testing.expectEqual(@as(u32, 0), full.idBank().isar[5]);

    const sdk_style = core.cortexM55(.{
        .security = true,
        .fpu = .double,
        .systicks = 2,
        .revision = .{ .variant = 0, .patch = 1 },
        .scs = .{ .prio_bits = 3, .dwt_comparators = 4, .fpb_code = 8, .sau_regions = 8 },
    });
    try std.testing.expectEqual(@as(u32, 0x410F_D221), sdk_style.cpuid);
    try std.testing.expectEqual(@as(u8, 0xE0), sdk_style.profile.prioMask());
    try std.testing.expectEqual(@as(u8, 8), sdk_style.scs.effectiveSau(true));

    const minimal = core.cortexM55(.{
        .security = false,
        .fpu = .none,
        .mve = false,
        .lob = false,
        .cache = false,
        .systicks = 1,
        .scs = .{ .dwt_comparators = 2, .fpb_code = 4, .mpu_regions_s = 4, .sau_regions = 8 },
    });
    try std.testing.expect(!minimal.hasFpu());
    try std.testing.expect(!minimal.has(.mve));
    try std.testing.expect(!minimal.has(.lob));
    try std.testing.expectEqual(@as(u4, 2), minimal.dwtComparators());
    try std.testing.expectEqual(@as(u8, 0), minimal.scs.effectiveSau(false));
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0 }, &minimal.idBank().mvfr);
}

test "effectiveDwtFor uses M55 CPUID default 4 and preserves explicit override" {
    const def: test_scs.ScsConfig = .{};
    const m55 = core.cortexM55(.{ .security = true, .fpu = .single, .systicks = 2 });
    const m85 = core.cortexM85(.{ .security = true, .fpu = .double, .systicks = 2 });
    const m33 = core.cortexM33(.{ .security = true, .fpu = .single, .systicks = 2 });
    try std.testing.expectEqual(@as(u4, 4), def.effectiveDwtFor(m55.cpuid));
    try std.testing.expectEqual(@as(u4, 8), def.effectiveDwtFor(m85.cpuid));
    try std.testing.expectEqual(@as(u4, 4), def.effectiveDwtFor(m33.cpuid));

    const eight_dwt: test_scs.ScsConfig = .{ .dwt_comparators = 8 };
    try std.testing.expectEqual(@as(u4, 8), eight_dwt.effectiveDwtFor(m55.cpuid));
}

test "cortexM55 applies configurable MPU (0..16), SAU (0..8), DWT (2/4/8), and FPB (4/8) defaults" {
    const mpu = chip_root.periph.mpu;
    const fpb = chip_root.periph.fpb;
    const sau = chip_root.periph.sau;
    const m55_cfg = core.cortexM55(.{
        .security = true,
        .fpu = .single,
        .systicks = 2,
        .scs = .{
            .irq_lines = 128,
            .prio_bits = 3,
            .sau_regions = 4,
            .mpu_regions_s = 12,
            .mpu_regions_ns = 16,
            .dwt_comparators = 2,
            .fpb_code = 4,
        },
    });
    var mpu_s = mpu.Mpu.init();
    var mpu_ns = mpu.Mpu.init();
    var sau_unit = sau.Sau.init();
    mpu_s.setRegions(m55_cfg.scs.mpu_regions_s);
    mpu_ns.setRegions(m55_cfg.scs.mpu_regions_ns);
    sau_unit.setRegions(m55_cfg.scs.effectiveSau(m55_cfg.security));
    try std.testing.expectEqual(@as(u32, 12 << 8), mpu_s.typeValue());
    try std.testing.expectEqual(@as(u32, 16 << 8), mpu_ns.typeValue());
    try std.testing.expectEqual(@as(u32, 4), sau_unit.typeValue());
    try std.testing.expectEqual(@as(u4, 2), m55_cfg.dwtComparators());
    try std.testing.expectEqual(@as(u32, 0x1000_0040), fpb.ctrlReset(m55_cfg.scs.fpb_code));

    const default_m55 = core.cortexM55(.{ .security = true, .fpu = .double, .systicks = 2 });
    try std.testing.expectEqual(@as(u4, 4), default_m55.dwtComparators());
    try std.testing.expectEqual(@as(u5, 8), default_m55.scs.fpb_code);
    try std.testing.expectEqual(@as(u8, 8), default_m55.scs.effectiveSau(true));
    try std.testing.expectEqual(@as(u8, 8), default_m55.scs.mpu_regions_s);
}
