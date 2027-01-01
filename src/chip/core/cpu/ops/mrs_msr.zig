//! MRS (T1) and MSR (T1, register): move a special register named by SYSm to
//! or from a core register. The semantics live in src/chip/core/cpu/sysreg.zig.
//!
//! Left unclaimed, so the core stops rather than guess: SP or PC as the core
//! register, a SYSm the register file does not model, an MSR mask of 0b00, and
//! a mask other than 0b10 on a non-xPSR register.
//!
//! The Non-secure aliases (MSP_NS and friends, SYSm 0x88 up) go to the other
//! Security state's bank in src/chip/core/banked.zig. They are privileged only;
//! from Non-secure state they read zero and ignore writes.
const std = @import("std");

const banked = @import("../../banked.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const regs = @import("../regs.zig");
const sysreg = @import("../sysreg.zig");

const chip_root = @import("../../../root.zig");

pub const encodings = struct {
    const mrs: u16 = 0xF3EF;
    /// MSR hw1 with Rn ([3:0]) masked out.
    const msr_mask: u16 = 0xFFF0;
    pub const msr: u16 = 0xF380;
    /// MRS hw2 = 0b1000 Rd SYSm.
    const mrs_hw2_mask: u16 = 0xF000;
    /// MSR hw2 = 0b10 0 0 mask 0b00 SYSm.
    const msr_hw2_mask: u16 = 0xF300;
    pub const hw2_space: u16 = 0x8000;
};

pub const group: op.Group = .{ .name = "mrs_msr", .decode = decode };

fn sysmOf(instr: Instr) u8 {
    return @truncate(instr.hw2);
}

fn maskOf(instr: Instr) u2 {
    return @intCast((instr.hw2 >> 10) & 0x3);
}

fn spOrPc(n: u4) bool {
    return n == 13 or n == 15;
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4) return null;
    const n = sysmOf(instr);
    if (!sysreg.known(n) and !nsAlias(n)) return null;
    if (instr.hw1 == encodings.mrs and instr.hw2 & encodings.mrs_hw2_mask == encodings.hw2_space) {
        const rd: u4 = @intCast((instr.hw2 >> 8) & 0xF);
        return if (spOrPc(rd)) null else mrs;
    }
    if (instr.hw1 & encodings.msr_mask != encodings.msr) return null;
    if (instr.hw2 & encodings.msr_hw2_mask != encodings.hw2_space) return null;
    if (spOrPc(@intCast(instr.hw1 & 0xF))) return null;
    const mask = maskOf(instr);
    if (mask == 0) return null;
    if (n > sysreg.sysm.xpsr_last and mask != 0b10) return null;
    return msr;
}

/// Whether SYSm names a Non-secure alias banked.zig answers.
fn nsAlias(n: u8) bool {
    const s = banked.sysm;
    return switch (n) {
        s.msp_ns, s.psp_ns, s.msplim_ns, s.psplim_ns => true,
        s.primask_ns, s.basepri_ns, s.basepri_max_ns, s.faultmask_ns, s.control_ns, s.sp_ns => true,
        else => false,
    };
}

const pacbti_control: u32 = regs.control_bits.bti_en | regs.control_bits.ubti_en |
    regs.control_bits.pac_en | regs.control_bits.upac_en;

fn mrs(cpu: *Cpu, instr: Instr) op.Error!void {
    const rd: u4 = @intCast((instr.hw2 >> 8) & 0xF);
    const n = sysmOf(instr);
    if (!cpu.profile.pacbti and sysreg.isPacKey(n)) return error.Undefined;
    if (!nsAlias(n)) {
        var value = sysreg.read(&cpu.regs, n);
        if (n == sysreg.sysm.control) {
            if (!cpu.profile.pacbti) value &= ~pacbti_control;
            if (cpu.banked.current != .secure) value &= ~regs.control_bits.sfpa;
        }
        return cpu.regs.set(rd, value);
    }
    const value = if (sysreg.privileged(&cpu.regs)) cpu.banked.readNs(&cpu.regs, n) else null;
    const visible = value orelse 0;
    cpu.regs.set(rd, if (n == banked.sysm.control_ns and !cpu.profile.pacbti) visible & ~pacbti_control else visible);
}

fn writeCurrent(cpu: *Cpu, n: u8, mask: u2, value: u32) void {
    const masked = switch (n) {
        sysreg.sysm.control => if (!cpu.profile.pacbti) value & ~pacbti_control else value,
        sysreg.sysm.basepri, sysreg.sysm.basepri_max => value & cpu.profile.prioMask(),
        else => value,
    };
    sysreg.write(&cpu.regs, n, mask, masked);
    if (n == sysreg.sysm.control and cpu.banked.current == .secure and
        (cpu.profile.fpu != .none or cpu.profile.mve))
    {
        const sfpa = regs.control_bits.sfpa;
        cpu.regs.control = (cpu.regs.control & ~sfpa) | (value & sfpa);
    }
}

fn msr(cpu: *Cpu, instr: Instr) op.Error!void {
    const value = cpu.regs.get(@intCast(instr.hw1 & 0xF));
    const n = sysmOf(instr);
    if (!cpu.profile.pacbti and sysreg.isPacKey(n)) return error.Undefined;
    if (!nsAlias(n)) return writeCurrent(cpu, n, maskOf(instr), value);
    if (sysreg.privileged(&cpu.regs)) {
        const masked = switch (n) {
            banked.sysm.control_ns => if (!cpu.profile.pacbti) value & ~pacbti_control else value,
            banked.sysm.basepri_ns, banked.sysm.basepri_max_ns => value & cpu.profile.prioMask(),
            else => value,
        };
        _ = cpu.banked.writeNs(&cpu.regs, n, masked);
    }
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_regs = chip_root.core.cpu.regs;

const mrs_msr = @This();

const branch_wide = chip_root.core.cpu.ops.branch.wide;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const exec = mrs_msr.group.decode(wide(hw1, hw2)) orelse return error.NotClaimed;
    try exec(cpu, wide(hw1, hw2));
}

fn fresh() test_Cpu {
    return .{ .bus = undefined, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
}

test "mrs r0, ipsr is the blink_hal encoding" {
    var cpu = fresh();
    cpu.regs.xpsr |= 0x2F;
    cpu.regs.low[0] = 0xDEAD;
    try run(&cpu, 0xF3EF, 0x8005);
    try std.testing.expectEqual(@as(u32, 0x2F), cpu.regs.low[0]);
}

test "msr primask, r1 then mrs r2, primask round-trips" {
    var cpu = fresh();
    cpu.regs.low[1] = 1;
    try run(&cpu, 0xF381, 0x8810);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.primask);
    try run(&cpu, 0xF3EF, 0x8210);
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[2]);
}

test "msr apsr_nzcvq and apsr_g write their own bits" {
    var cpu = fresh();
    cpu.regs.low[3] = 0xFFFF_FFFF;
    try run(&cpu, 0xF383, 0x8800); // msr apsr_nzcvq, r3
    try std.testing.expectEqual(0xF800_0000 | test_regs.xpsr_bits.thumb, cpu.regs.xpsr);
    try run(&cpu, 0xF383, 0x8400); // msr apsr_g, r3
    try std.testing.expectEqual(@as(u32, 0x000F_0000), cpu.regs.xpsr & 0x000F_0000);
}

test "unclaimed: SP or PC operands, mask 00, a non-10 mask off xPSR" {
    try std.testing.expect(mrs_msr.group.decode(wide(0xF3EF, 0x8D05)) == null);
    try std.testing.expect(mrs_msr.group.decode(wide(0xF38D, 0x8810)) == null);
    try std.testing.expect(mrs_msr.group.decode(wide(0xF381, 0x8010)) == null);
    try std.testing.expect(mrs_msr.group.decode(wide(0xF381, 0x8C10)) == null);
}

test "branch_wide does not claim these encodings first" {
    try std.testing.expect(branch_wide.group.decode(wide(0xF3EF, 0x8005)) == null);
    try std.testing.expect(branch_wide.group.decode(wide(0xF381, 0x8810)) == null);
}

test "msr psplim, r12 is the ThreadX scheduler encoding and mrs reads it back" {
    var cpu = fresh();
    cpu.regs.low[12] = 0x2201_0204;
    try run(&cpu, 0xF38C, 0x880B); // msr psplim, r12
    try std.testing.expectEqual(@as(u32, 0x2201_0200), cpu.regs.psplim);
    try run(&cpu, 0xF3EF, 0x800B); // mrs r0, psplim
    try std.testing.expectEqual(@as(u32, 0x2201_0200), cpu.regs.low[0]);
    try run(&cpu, 0xF3EF, 0x810A); // mrs r1, msplim
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[1]);
}

test "msr msp_ns, r2 from Secure reaches the Non-secure bank, the cpu1_pingpong_ipc encoding" {
    var cpu = fresh();
    cpu.regs.low[2] = 0x2210_0403;
    try run(&cpu, 0xF382, 0x8888); // msr msp_ns, r2
    try std.testing.expectEqual(@as(u32, 0x2210_0400), cpu.banked.other.msp);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.msp);
    try run(&cpu, 0xF3EF, 0x8388); // mrs r3, msp_ns
    try std.testing.expectEqual(@as(u32, 0x2210_0400), cpu.regs.low[3]);
}

test "the _NS forms are privileged only and Non-secure state reads zero" {
    var cpu = fresh();
    cpu.regs.control = test_regs.control_bits.npriv;
    cpu.regs.low[2] = 0x2210_0400;
    try run(&cpu, 0xF382, 0x8888);
    try std.testing.expectEqual(@as(u32, 0), cpu.banked.other.msp);
    cpu.regs.control = 0;
    cpu.banked.other.psp = 0x1234_5678;
    cpu.banked.current = .non_secure;
    cpu.regs.low[0] = 0xFFFF;
    try run(&cpu, 0xF3EF, 0x8089); // mrs r0, psp_ns
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[0]);
}

test "nsAlias names the banked.zig codes and nothing between them" {
    try std.testing.expect(mrs_msr.nsAlias(0x88) and mrs_msr.nsAlias(0x94) and mrs_msr.nsAlias(0x98));
    try std.testing.expect(mrs_msr.nsAlias(0x92) and !mrs_msr.nsAlias(0x8C) and !mrs_msr.nsAlias(0x95) and !mrs_msr.nsAlias(0x99));
    try std.testing.expect(mrs_msr.group.decode(wide(0xF3EF, 0x808C)) == null);
    try std.testing.expect(mrs_msr.group.decode(wide(0xF382, 0x8488)) == null); // mask 01
}

test "M33 CONTROL reads zero for PACBTI enables and ignores writes to them" {
    var cpu = fresh();
    cpu.profile = chip_root.core.cpu.decode.profile.Profile.m33;
    const enables = test_regs.control_bits.bti_en | test_regs.control_bits.ubti_en |
        test_regs.control_bits.pac_en | test_regs.control_bits.upac_en;
    cpu.regs.low[1] = enables;
    try run(&cpu, 0xF381, 0x8814); // msr control, r1
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & enables);
    try run(&cpu, 0xF3EF, 0x8014); // mrs r0, control
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[0] & enables);
}

test "M55 treats CONTROL PACBTI enables as RAZ/WI and refuses PAC_KEY moves" {
    const profile = chip_root.core.cpu.decode.profile.Profile;
    const t_sysreg = chip_root.core.cpu.sysreg;
    var cpu: test_Cpu = .{ .bus = undefined, .profile = profile.m55, .regs = .{ .xpsr = test_regs.xpsr_bits.thumb } };
    cpu.regs.control = 0xF6;
    cpu.banked.other.control = 0xF7;

    try run(&cpu, 0xF3EF, 0x8014); // MRS R0, CONTROL
    try std.testing.expectEqual(@as(u32, 0x06), cpu.regs.get(0));
    try run(&cpu, 0xF3EF, 0x8194); // MRS R1, CONTROL_NS
    try std.testing.expectEqual(@as(u32, 0x07), cpu.regs.get(1));

    cpu.regs.set(2, 0xF2);
    try run(&cpu, 0xF382, 0x8814); // MSR CONTROL, R2
    try std.testing.expectEqual(@as(u32, 0x02), t_sysreg.read(&cpu.regs, t_sysreg.sysm.control) & 0xF7);
    cpu.regs.set(3, 0xF3);
    try run(&cpu, 0xF383, 0x8894); // MSR CONTROL_NS, R3
    try std.testing.expectEqual(@as(u32, 0x03), cpu.banked.other.control);

    try std.testing.expectError(error.Undefined, run(&cpu, 0xF3EF, 0x8020)); // MRS R0, PAC_KEY_P_0
    try std.testing.expectError(error.Undefined, run(&cpu, 0xF382, 0x8824)); // MSR PAC_KEY_U_0, R2
}

test "CONTROL.SFPA is RAZ/WI in Non-secure state and writable in Secure state" {
    var cpu = fresh();
    cpu.regs.control = test_regs.control_bits.npriv | test_regs.control_bits.fpca;
    cpu.regs.low[1] = test_regs.control_bits.sfpa;
    try run(&cpu, 0xF381, 0x8814); // Secure unprivileged MSR CONTROL, r1 sets SFPA
    try std.testing.expectEqual(test_regs.control_bits.sfpa, cpu.regs.control & test_regs.control_bits.sfpa);
    cpu.banked.current = .non_secure;
    try run(&cpu, 0xF3EF, 0x8014); // Non-secure MRS r0, CONTROL reads SFPA as 0
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[0] & test_regs.control_bits.sfpa);
    cpu.regs.control = 0;
    try run(&cpu, 0xF381, 0x8814); // Non-secure MSR CONTROL, r1 ignores SFPA
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_regs.control_bits.sfpa);
}

test "Secure MSR/MRS BASEPRI_MAX_NS (SYSm 0x92) only raises Non-secure BASEPRI" {
    var cpu = fresh();
    cpu.banked.current = .secure;
    cpu.regs.low[1] = 0x40;
    try run(&cpu, 0xF381, 0x8892); // MSR BASEPRI_MAX_NS, r1 -> 0 -> 0x40
    try std.testing.expectEqual(@as(u32, 0x40), cpu.banked.other.basepri);
    cpu.regs.low[1] = 0x80;
    try run(&cpu, 0xF381, 0x8892); // Lower priority (larger value) ignored
    try std.testing.expectEqual(@as(u32, 0x40), cpu.banked.other.basepri);
    cpu.regs.low[1] = 0x00;
    try run(&cpu, 0xF381, 0x8892); // Zero ignored by BASEPRI_MAX_NS
    try std.testing.expectEqual(@as(u32, 0x40), cpu.banked.other.basepri);
    cpu.regs.low[1] = 0x20;
    try run(&cpu, 0xF381, 0x8892); // Higher priority (smaller non-zero) taken
    try std.testing.expectEqual(@as(u32, 0x20), cpu.banked.other.basepri);
    try run(&cpu, 0xF3EF, 0x8292); // MRS r2, BASEPRI_MAX_NS
    try std.testing.expectEqual(@as(u32, 0x20), cpu.regs.low[2]);
}
