//! TT, TTT, TTA and TTAT (T1, 0xE84n 0xFxxx) on the Zig core (RA8EMU-352).
//!
//! The decode and the response word are src/chip/core/tt.zig's. The answer comes from
//! the core's attribution source; the board's is built from the SAU the
//! firmware programmed (src/chip/core/cpu/sau_source.zig).
//!
//! The security half is reported only from the Secure state. The MPU half
//! (MREGION, MRVALID, R, RW, and the NSR/NSRW they feed) comes from the
//! core's MPU through src/chip/core/cpu/tt_mpu.zig (RA8EMU-276); the T bit checks
//! it unprivileged.
//!
//! The answer comes from the core's own SAU and the RA8 IDAU
//! (src/chip/core/cpu/attribution.zig), RA8EMU-352.
const std = @import("std");

const attribution = @import("../attribution.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const regs = @import("../regs.zig");
const sysreg = @import("../sysreg.zig");
const tt = @import("../../tt.zig");
const tt_mpu = @import("../tt_mpu.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const group: op.Group = .{ .name = "tt", .decode = decode, .oracle = true };

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    _ = tt.decode(instr.hw1, instr.hw2) orelse return null;
    return testTarget;
}

fn testTarget(cpu: *Cpu, instr: Instr) op.Error!void {
    const form = tt.decode(instr.hw1, instr.hw2).?;
    const secure = cpu.banked.current == .secure;
    if (!secure and form.alternate) return error.Undefined;
    const target = cpu.regs.get(form.rn);
    const security = attribution.respond(cpu.attribution, target, secure);
    const privileged = sysreg.privileged(&cpu.regs);
    const check_priv = if (secure and form.alternate)
        !form.unprivileged and (cpu.banked.other.control & regs.control_bits.npriv == 0)
    else
        privileged and !form.unprivileged;
    const view: tt_mpu.View = .{ .privileged = check_priv, .reports_region = privileged };
    const unit = if (cpu.mpu) |check|
        check.unitFor(if (secure and !form.alternate) .secure else .non_secure)
    else
        null;
    cpu.regs.set(form.rd, tt_mpu.merge(security, tt_mpu.half(unit, target, view)));
}

const ops_tt = @This();

const sau = chip_root.periph.sau;

const field = chip_root.core.csel.tt.field;

const cpu_mod = chip_root.core.cpu.cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const SauSource = cpu_mod.sau_source.SauSource;

const both = field.r | field.rw;

/// Non-secure SRAM in region 0, a callable veneer page in region 1.
fn bootMap() sau.Sau {
    var unit = sau.Sau{ .ctrl = 1 };
    unit.table[0] = sau.Region.fromPair(0x3210_0000, 0x3217_FFE0 | 1);
    unit.table[1] = sau.Region.fromPair(0x0200_8000, 0x0200_8FE0 | 2 | 1);
    return unit;
}

/// TT r3, r0 (0xE840 0xF300), or TTA r3, r0 with `alternate`.
fn test_tt(alternate: bool) test_Instr {
    const second: u16 = if (alternate) 0xF380 else 0xF300;
    return .{ .address = fixture.base, .hw1 = 0xE840, .hw2 = second, .size = 4 };
}

fn run(cpu: *cpu_mod.Cpu, instr: test_Instr, target: u32) !u32 {
    cpu.regs.set(0, target);
    try ops_tt.group.decode(instr).?(cpu, instr);
    return cpu.regs.get(3);
}

test "TT claims the four T1 forms and nothing else" {
    try std.testing.expect(ops_tt.group.decode(test_tt(false)) != null);
    try std.testing.expect(ops_tt.group.decode(test_tt(true)) != null);
    try std.testing.expect(ops_tt.group.decode(.{ .address = 0, .hw1 = 0xE840, .hw2 = 0x3000, .size = 4 }) == null);
    try std.testing.expect(ops_tt.group.decode(.{ .address = 0, .hw1 = 0xE840, .size = 2 }) == null);
}

test "with no source TT answers every address Secure" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    try std.testing.expectEqual(both | field.s, try run(&cpu, test_tt(false), 0x3210_0040));
}

test "TT in Secure state reports the SAU region and the Non-secure bits" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    var unit = bootMap();
    var source = SauSource{ .unit = &unit };
    cpu.attribution = source.source();
    const ns = try run(&cpu, test_tt(true), 0x3210_0040);
    try std.testing.expectEqual(both | field.srvalid | field.nsr | field.nsrw, ns);
    const secure = try run(&cpu, test_tt(false), 0x2200_0000);
    try std.testing.expect(secure & field.s != 0);
    try std.testing.expect(secure & field.nsrw == 0);
    const veneer = try run(&cpu, test_tt(false), 0x0200_8010);
    try std.testing.expectEqual(@as(u32, 1), veneer >> field.sregion_shift & 0xFF);
}

test "TT in Non-secure state reports only the MPU half" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    var unit = bootMap();
    var source = SauSource{ .unit = &unit };
    cpu.attribution = source.source();
    cpu.banked.switchTo(&cpu.regs, .non_secure);
    try std.testing.expectEqual(both, try run(&cpu, test_tt(false), 0x3210_0040));
}

test "the SAU source attributes fetches the way SG and INVEP need" {
    var unit = bootMap();
    var source = SauSource{ .unit = &unit };
    const attr = source.source();
    try std.testing.expectEqual(cpu_mod.attribution.State.non_secure, attr.of(0x3210_0040));
    try std.testing.expectEqual(cpu_mod.attribution.State.callable, attr.of(0x0200_8010));
    try std.testing.expectEqual(cpu_mod.attribution.State.secure, attr.of(0x0200_0000));
}
