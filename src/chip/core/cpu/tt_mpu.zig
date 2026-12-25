//! The MPU half of a TT response on the Zig core (RA8EMU-276).
//!
//! TT, TTT, TTA and TTAT report what the MPU would let an access to the
//! target do. The rules are the ones RA8EMU-369's data check enforces
//! (src/chip/core/cpu/mpu_check.zig), read from the same table:
//!   - the highest-numbered enabled region covering the target decides; R is
//!     set when a load is allowed there, RW when a store is too;
//!   - an address no region covers falls to the background, readable and
//!     writable only by privileged code with CTRL.PRIVDEFENA;
//!   - a disabled MPU, an absent one, or the PPB is the default map: R and RW.
//! MREGION and MRVALID name the deciding region, and read as zero when the
//! TT itself runs unprivileged: the region number is privileged information
//! (Armv8-M ARM DDI0553, TT_RESP). NSR and NSRW are R and RW for an address
//! attributed Non-secure, so `merge` recomputes them from this half.
//!
//! The A bit asks for the Non-secure MPU (falling back to the single bank when
//! no separate Non-secure MPU is attached).
const std = @import("std");

const background = @import("../../periph/mpu/background.zig");
const mpu = @import("../../periph/mpu/mpu.zig");
const mpu_check = @import("mpu_check.zig");
const tt = @import("../tt.zig");

const chip_root = @import("../../root.zig");
const fixture = @import("exception/test_ram.zig");

const f = tt.field;
const mregion_mask: u32 = 0xFF;
const mrvalid: u32 = 1 << 16;
const default_map: u32 = f.r | f.rw;
/// Every bit this half owns, cleared from the security half before merging.
const owned: u32 = mregion_mask | mrvalid | f.r | f.rw | f.nsr | f.nsrw;

/// How the TT looks at the MPU.
pub const View = struct {
    /// The privilege the access is checked at: the core's, or unprivileged
    /// for TTT and TTAT.
    privileged: bool,
    /// Whether the TT itself runs privileged, which decides if the region
    /// number is reported.
    reports_region: bool,
};

/// MREGION, MRVALID, R and RW for `target`.
pub fn half(unit: ?*const mpu.Mpu, target: u32, view: View) u32 {
    const table = unit orelse return default_map;
    if (!table.on()) return default_map;
    if (target >= mpu_check.ppb.first and target <= mpu_check.ppb.last) return default_map;
    const index = regionIndex(table, target) orelse
        return if (background.refuses(table, view.privileged)) 0 else default_map;
    const region = table.table[index];
    var word: u32 = 0;
    if (view.reports_region) word |= mrvalid | @as(u32, @intCast(index));
    if (region.refuses(.load, view.privileged) == .allowed) {
        word |= f.r;
        if (region.refuses(.store, view.privileged) == .allowed) word |= f.rw;
    }
    return word;
}

/// The security half with this half laid over it. NSR and NSRW follow R and
/// RW for an address the security half attributes Non-secure.
pub fn merge(security: u32, mpu_half: u32) u32 {
    const non_secure = security & f.nsr != 0;
    var word = (security & ~owned) | mpu_half;
    if (non_secure) {
        if (mpu_half & f.r != 0) word |= f.nsr;
        if (mpu_half & f.rw != 0) word |= f.nsrw;
    }
    return word;
}

/// The highest-numbered enabled region covering `at`, the one that decides.
fn regionIndex(table: *const mpu.Mpu, at: u32) ?usize {
    var i: usize = @min(table.region_count, @as(u8, mpu.geometry.max_regions));
    while (i > 0) {
        i -= 1;
        if (table.table[i].covers(at)) return i;
    }
    return null;
}

const ops_tt = chip_root.core.cpu.ops.tt;

const sau = chip_root.periph.sau;

const test_mpu = chip_root.periph.mpu;

const test_mpu_check = chip_root.core.cpu.board_bus.mpu_check;

const test_field = chip_root.core.csel.tt.field;

const cpu_mod = chip_root.core.cpu.cpu;

const tt_mpu = cpu_mod.tt_mpu;

const Instr = chip_root.core.cpu.instr.Instr;

const SauSource = cpu_mod.sau_source.SauSource;

const both = test_field.r | test_field.rw;

const ns_both = test_field.nsr | test_field.nsrw;

const test_mrvalid = tt_mpu.mrvalid;

/// Region 0 read-write for everyone, 1 read-only for everyone, 2 privileged
/// only. All three sit in Non-secure SRAM (SAU region 0).
const open_at: u32 = 0x3210_0040;

const read_only_at: u32 = 0x3210_0410;

const privileged_at: u32 = 0x3210_0810;

/// Non-secure SRAM no MPU region covers.
const uncovered_at: u32 = 0x3210_2000;

fn sauMap() sau.Sau {
    var unit = sau.Sau{ .ctrl = 1 };
    unit.table[0] = sau.Region.fromPair(0x3210_0000, 0x3217_FFE0 | 1);
    unit.table[1] = sau.Region.fromPair(0x0200_8000, 0x0200_8FE0 | 2 | 1);
    return unit;
}

fn test_region(base: u32, rbar_bits: u32) test_mpu.Region {
    return test_mpu.Region.fromPair(
        base | rbar_bits,
        ((base + 0x3FF) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
}

fn mpuMap(ctrl: u32) test_mpu.Mpu {
    var unit = test_mpu.Mpu{};
    unit.table[0] = test_region(0x3210_0000, test_mpu.field.rbar_ap_unprivileged);
    unit.table[1] = test_region(0x3210_0400, test_mpu.field.rbar_ap_unprivileged | test_mpu.field.rbar_ap_ro);
    unit.table[2] = test_region(0x3210_0800, 0);
    unit.ctrl = ctrl;
    return unit;
}

/// TT r3, r0 with the A and T bits as given: TT, TTT, TTA, TTAT.
fn form(alternate: bool, unprivileged: bool) Instr {
    var second: u16 = 0xF300;
    if (alternate) second |= 0x80;
    if (unprivileged) second |= 0x40;
    return .{ .address = fixture.base, .hw1 = 0xE840, .hw2 = second, .size = 4 };
}

const Rig = struct {
    ram: fixture.Ram = .{},
    sau_unit: sau.Sau = undefined,
    source: SauSource = undefined,
    unit: test_mpu.Mpu = undefined,
    check: test_mpu_check.Check = undefined,
    cpu: cpu_mod.Cpu = undefined,

    fn init(self: *Rig, ctrl: u32) !void {
        self.* = .{};
        self.sau_unit = sauMap();
        self.source = .{ .unit = &self.sau_unit };
        self.unit = mpuMap(ctrl);
        self.check = .{ .unit = &self.unit };
        self.cpu = try fixture.boot(&self.ram);
        self.cpu.attribution = self.source.source();
        self.cpu.mpu = &self.check;
    }

    fn run(self: *Rig, instr: Instr, target: u32) !u32 {
        self.cpu.regs.set(0, target);
        try ops_tt.group.decode(instr).?(&self.cpu, instr);
        return self.cpu.regs.get(3);
    }
};

const test_on = test_mpu.field.ctrl_enable;

const privdef = test_mpu.field.ctrl_enable | test_mpu.field.ctrl_privdefena;

const ns_secure_half = test_field.srvalid | ns_both;

test "each form reports the deciding region and its permissions" {
    var rig: Rig = undefined;
    try rig.init(test_on);
    const Case = struct { a: bool, t: bool, at: u32, want: u32 };
    const cases = [_]Case{
        .{ .a = false, .t = false, .at = open_at, .want = ns_secure_half | test_mrvalid | both },
        .{ .a = true, .t = false, .at = open_at, .want = ns_secure_half | test_mrvalid | both },
        .{ .a = false, .t = true, .at = open_at, .want = ns_secure_half | test_mrvalid | both },
        .{ .a = true, .t = true, .at = open_at, .want = ns_secure_half | test_mrvalid | both },
        .{
            .a = false,
            .t = false,
            .at = read_only_at,
            .want = test_field.srvalid | test_field.nsr | test_mrvalid | 1 | test_field.r,
        },
        .{
            .a = true,
            .t = true,
            .at = read_only_at,
            .want = test_field.srvalid | test_field.nsr | test_mrvalid | 1 | test_field.r,
        },
        .{ .a = false, .t = false, .at = privileged_at, .want = ns_secure_half | test_mrvalid | 2 | both },
        .{ .a = true, .t = false, .at = privileged_at, .want = ns_secure_half | test_mrvalid | 2 | both },
        .{ .a = false, .t = true, .at = privileged_at, .want = test_field.srvalid | test_mrvalid | 2 },
        .{ .a = true, .t = true, .at = privileged_at, .want = test_field.srvalid | test_mrvalid | 2 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.want, try rig.run(form(case.a, case.t), case.at));
    }
}

test "an address no region covers falls to the background" {
    var rig: Rig = undefined;
    try rig.init(test_on);
    try std.testing.expectEqual(test_field.srvalid, try rig.run(form(false, false), uncovered_at));
    try rig.init(privdef);
    try std.testing.expectEqual(test_field.srvalid | both | ns_both, try rig.run(form(false, false), uncovered_at));
    try std.testing.expectEqual(test_field.srvalid, try rig.run(form(false, true), uncovered_at));
}

test "a disabled MPU answers with the default map and no region" {
    var rig: Rig = undefined;
    try rig.init(0);
    try std.testing.expectEqual(ns_secure_half | both, try rig.run(form(false, false), privileged_at));
    try std.testing.expectEqual(ns_secure_half | both, try rig.run(form(false, true), privileged_at));
}

test "Secure memory keeps S and reports the MPU half without NSR or NSRW" {
    var rig: Rig = undefined;
    try rig.init(privdef);
    const word = try rig.run(form(false, false), 0x2200_0000);
    try std.testing.expectEqual(test_field.s | both, word);
}

test "an unprivileged core gets permissions but never the region number" {
    const unit = mpuMap(test_on);
    const view: tt_mpu.View = .{ .privileged = false, .reports_region = false };
    try std.testing.expectEqual(both, tt_mpu.half(&unit, open_at, view));
    try std.testing.expectEqual(@as(u32, 0), tt_mpu.half(&unit, privileged_at, view));
}

test "the PPB and an absent MPU answer with the default map" {
    const unit = mpuMap(test_on);
    const view: tt_mpu.View = .{ .privileged = false, .reports_region = true };
    try std.testing.expectEqual(both, tt_mpu.half(&unit, 0xE000_ED00, view));
    try std.testing.expectEqual(both, tt_mpu.half(null, open_at, view));
}

test "merge keeps the security half and recomputes NSR and NSRW" {
    const security = test_field.srvalid | both | ns_both;
    try std.testing.expectEqual(
        test_field.srvalid | test_mrvalid | test_field.r | test_field.nsr,
        tt_mpu.merge(security, test_mrvalid | test_field.r),
    );
    try std.testing.expectEqual(test_field.s, tt_mpu.merge(test_field.s | both, 0));
}

test "TTA and TTAT in Non-secure state raise Undefined" {
    var rig: Rig = undefined;
    try rig.init(test_on);
    rig.cpu.banked.switchTo(&rig.cpu.regs, .non_secure);
    try std.testing.expectError(error.Undefined, rig.run(form(true, false), open_at));
    try std.testing.expectError(error.Undefined, rig.run(form(true, true), open_at));
}

test "dual-bank MPU routes TT vs TTA and checks CONTROL_NS.nPRIV for TTA" {
    var rig: Rig = undefined;
    try rig.init(test_on);
    var unit_ns = test_mpu.Mpu{ .ctrl = test_on };
    unit_ns.table[3] = test_region(0x3210_0800, 0); // privileged-only region 3 in MPU_NS
    rig.check.unit_ns = &unit_ns;
    rig.check.state = &rig.cpu.banked.current;
    // Secure TT sees MPU_S region 2; Secure TTA sees MPU_NS region 3.
    try std.testing.expectEqual(ns_secure_half | test_mrvalid | 2 | both, try rig.run(form(false, false), privileged_at));
    try std.testing.expectEqual(ns_secure_half | test_mrvalid | 3 | both, try rig.run(form(true, false), privileged_at));
    // TTA honors CONTROL_NS.nPRIV: unprivileged NS cannot read privileged-only MPU_NS region 3.
    rig.cpu.banked.other.control = chip_root.core.cpu.regs.control_bits.npriv;
    try std.testing.expectEqual(test_field.srvalid | test_mrvalid | 3, try rig.run(form(true, false), privileged_at));
    // Non-secure TT reads MPU_NS region 3.
    rig.cpu.banked.other.control = 0;
    rig.cpu.banked.switchTo(&rig.cpu.regs, .non_secure);
    try std.testing.expectEqual(test_mrvalid | 3 | both, try rig.run(form(false, false), privileged_at));
}
