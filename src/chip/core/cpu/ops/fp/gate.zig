//! ExecuteFPCheck() in front of the FP and MVE groups (RA8EMU-170). The
//! decode table wraps each of those groups with `gated`, so an instruction
//! that passes its condition first finishes any pending lazy preservation
//! (FPCCR.LSPACT, RA8EMU-163), then opens a new FP context: with
//! FPCCR.ASPEN set and CONTROL.FPCA clear, FPSCR loads from FPDSCR and FPCA
//! is set.
//!
//! Before any of that, CheckCPEnabled(10) (RA8EMU-145): with CPACR.CP10
//! refusing the access the instruction raises UsageFault.NOCP and touches no
//! FP state. NSACR is not modelled, so the check reads the CPACR the core
//! holds as the Secure one, as VLLDM/VLSTM already do.
//!
//! The wrapper decodes the instruction a second time when it runs, because
//! a group's decode hands back a bare function with nothing to close over.
const std = @import("std");

const regs = @import("../../regs.zig");

const cpacr = @import("../../fpu/cpacr.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const fp_mem = @import("mem.zig");
const fp_system = @import("system.zig");
const Instr = @import("../../instr.zig").Instr;
const lazy = @import("../../fpu/lazy.zig");
const mpu_check = @import("../../mpu_check.zig");
const op = @import("../../op.zig");
const sysreg = @import("../../sysreg.zig");

const chip_root = @import("../../../../root.zig");
const fixture = @import("../../exception/test_ram.zig");

/// The same group, with ExecuteFPCheck() ahead of every instruction it runs.
pub fn gated(comptime inner: op.Group) op.Group {
    const Wrap = struct {
        fn decode(instr: Instr) ?op.Exec {
            return if (inner.decode(instr) != null) &exec else null;
        }

        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            try check(cpu);
            const run = inner.decode(instr).?;
            return run(cpu, instr);
        }
    };
    return .{ .name = inner.name, .decode = &Wrap.decode, .oracle = inner.oracle };
}

/// VLDR FPCXT_NS on an inactive context is the one memory-system-register
/// form that deliberately avoids ExecuteFPCheck and FP context creation.
pub fn gatedFpMemory(comptime inner: op.Group) op.Group {
    const Wrap = struct {
        fn decode(instr: Instr) ?op.Exec {
            return if (inner.decode(instr) != null) &exec else null;
        }

        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            if (fp_mem.isFpcxt(instr) and cpu.banked.current != .secure) return error.Undefined;
            if (fp_mem.isInactiveFpcxtNs(instr)) {
                try checkFpcxtNs(cpu);
            } else {
                try check(cpu);
            }
            return inner.decode(instr).?(cpu, instr);
        }
    };
    return .{ .name = inner.name, .decode = &Wrap.decode, .oracle = inner.oracle };
}

/// VMRS/VMSR FPCXT_NS avoids ExecuteFPCheck (DDI0553 C2.4.406/407) and only
/// runs PreserveFPState when active; Non-secure FPCXT faults UNDEFINED first.
pub fn gatedFpSystem(comptime inner: op.Group) op.Group {
    const Wrap = struct {
        fn decode(instr: Instr) ?op.Exec {
            return if (inner.decode(instr) != null) &exec else null;
        }

        fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
            if (fp_system.isFpcxt(instr) and cpu.banked.current != .secure) return error.Undefined;
            if (fp_system.isFpcxtNs(instr)) {
                try checkFpcxtNs(cpu);
            } else {
                try check(cpu);
            }
            return inner.decode(instr).?(cpu, instr);
        }
    };
    return .{ .name = inner.name, .decode = &Wrap.decode, .oracle = inner.oracle };
}

/// DDI0553 FPCXT_NS gate: never calls ExecuteFPCheck/touch(); when active,
/// finishes any pending lazy preservation before accessing SFPA/FPSCR.
fn checkFpcxtNs(cpu: *Cpu) op.Error!void {
    const inactive = cpu.fp.context.fpccr.aspen == 1 and
        cpu.regs.control & regs.control_bits.fpca == 0;
    if (inactive) return;
    if (lazy.pending(&cpu.fp)) {
        try preserve(cpu);
        if (cpu.fp.context.fpccr.s == 1 and cpu.banked.current == .non_secure) hideSecure(cpu);
    }
}

/// The checks an FP or MVE instruction makes before it touches FP state.
pub fn check(cpu: *Cpu) op.Error!void {
    const verdict = cpacr.check(.{ .cpacr = cpu.fp.cpacr, .privileged = sysreg.privileged(&cpu.regs) });
    if (!verdict.enabled) return error.NoCoprocessor;
    if (lazy.pending(&cpu.fp)) {
        try preserve(cpu);
        if (cpu.fp.context.fpccr.s == 1 and cpu.banked.current == .non_secure) hideSecure(cpu);
    }
    cpu.regs.control = cpu.fp.context.touch(
        cpu.regs.control,
        cpu.banked.current,
        &cpu.fp.fpscr,
        &cpu.fp.vpr,
    );
}

/// A Secure context the deferred push just saved while Non-secure code
/// runs: S0-S15 and FPSCR, and S16-S31 with FPCCR.TS, are cleared so the
/// Non-secure instruction cannot read Secure values (RA8EMU-165).
fn hideSecure(cpu: *Cpu) void {
    const n: usize = if (cpu.fp.context.fpccr.ts == 1) 32 else 16;
    for (0..n) |i| {
        cpu.fp.bank.writeS(@intCast(i), 0);
    }
    cpu.fp.fpscr = @TypeOf(cpu.fp.fpscr).fromBits(0);
    cpu.fp.vpr = .{};
}

/// PreserveFPState under the MPU as the lazy entry saw it: privileged as
/// FPCCR.USER says and at negative priority while FPCCR.HFRDY is clear
/// (DDI0553 AccType_LAZYFP). A refusal is MemManage MLSPERR (RA8EMU-621).
fn preserve(cpu: *Cpu) op.Error!void {
    const m = cpu.mpu orelse return push(cpu, null);
    const armed = m.armed;
    const privileged = m.privileged;
    const override_state = m.override_state;
    defer {
        m.armed = armed;
        m.privileged = privileged;
        m.override_state = override_state;
    }
    const fpccr = cpu.fp.context.fpccr;
    m.armForState(fpccr.user == 0, fpccr.hfrdy == 0, if (fpccr.s == 1) .secure else .non_secure);
    return push(cpu, m);
}

/// The push itself: an MPU refusal is MLSPERR, a Security Attribution
/// refusal SecureFault LSPERR, any other bus error BusFault LSPERR.
fn push(cpu: *Cpu, m: ?*mpu_check.Check) op.Error!void {
    lazy.preserve(cpu.bus, &cpu.fp) catch |err| {
        if (m) |c| if (c.take() != null) return error.LazyMemManage;
        return switch (err) {
            error.LazyPreserveError, error.SecurityViolation => error.LazyPreserveError,
            error.Unmapped => error.LazyBusFault,
        };
    };
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const ops = chip_root.core.cpu.ops;

const test_fpca: u32 = 1 << 2;

const test_gated = ops.fp.gate.gated(ops.fp.arith.group);

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const exec = test_gated.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn fresh() test_Cpu {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.cpacr = chip_root.core.cpu.fpu.cpacr.full_access;
    return cpu;
}

test "the gated group keeps its name and claims the same encodings" {
    try std.testing.expectEqualStrings(ops.fp.arith.group.name, test_gated.name);
    try std.testing.expect(test_gated.decode(wide(0xEE30, 0x0A81)) != null);
    try std.testing.expect(test_gated.decode(wide(0xF000, 0xB800)) == null);
}

test "the first FP op sets FPCA and seeds FPSCR from FPDSCR before it runs" {
    var cpu = fresh();
    cpu.fp.context.writeFpdscr(0x00C0_0000); // RMode towards zero
    cpu.fp.fpscr = @bitCast(@as(u32, 0x8000_0010)); // N, IXC
    cpu.fp.bank.writeS(1, 0x3F80_0000); // 1.0
    cpu.fp.bank.writeS(2, 0x3380_0000); // 2^-24
    try test_run(&cpu, 0xEE30, 0x0A81); // vadd.f32 s0, s1, s2
    try std.testing.expectEqual(
        test_fpca | chip_root.core.cpu.regs.control_bits.sfpa,
        cpu.regs.control & (test_fpca | chip_root.core.cpu.regs.control_bits.sfpa),
    );
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.context.fpccr.s);
    // Rounded towards zero, so the sum stays 1.0 and only IXC is set.
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u32, 0x00C4_0010), cpu.fp.fpscr.bits());
}

test "with FPCA already set the FPSCR carries over" {
    var cpu = fresh();
    cpu.regs.control = test_fpca | chip_root.core.cpu.regs.control_bits.sfpa;
    cpu.fp.context.writeFpdscr(0x00C0_0000);
    cpu.fp.fpscr = @bitCast(@as(u32, 0x8004_0000));
    cpu.fp.bank.writeS(1, 0x3F80_0000);
    cpu.fp.bank.writeS(2, 0x3F80_0000);
    try test_run(&cpu, 0xEE30, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0x4000_0000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u32, 0x8004_0000), cpu.fp.fpscr.bits());
}

test "ASPEN clear leaves CONTROL alone" {
    var cpu = fresh();
    cpu.fp.context.writeFpccr(0);
    try test_run(&cpu, 0xEE30, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control);
}

test "the decode table routes FP encodings through the gate" {
    var cpu = fresh();
    const hit = chip_root.core.cpu.decode.decode(wide(0xEE30, 0x0A81)) orelse return error.NotClaimed;
    try hit.exec(&cpu, wide(0xEE30, 0x0A81));
    try std.testing.expectEqual(test_fpca, cpu.regs.control & test_fpca);
}

test "a pending lazy preservation is written before the FP op runs" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const at = fixture.msp_top - 0x48;
    cpu.fp.context.writeFpcar(at);
    cpu.fp.context.fpccr.lspact = 1;
    cpu.fp.bank.writeS(0, 0x1111_1111);
    cpu.fp.bank.writeS(1, 0x3F80_0000);
    cpu.fp.bank.writeS(2, 0x3F80_0000);
    cpu.fp.fpscr = @bitCast(@as(u32, 0x2004_0000));
    try test_run(&cpu, 0xEE30, 0x0A81); // vadd.f32 s0, s1, s2
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.context.fpccr.lspact);
    // The old S0 and FPSCR went to the frame; the add then ran on fresh state.
    try std.testing.expectEqual(@as(u32, 0x1111_1111), ram.word(at));
    try std.testing.expectEqual(@as(u32, 0x2004_0000), ram.word(at + 0x40));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), cpu.fp.bank.readS(0));
}

test "no lazy preservation pending leaves memory alone" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const at = fixture.msp_top - 0x48;
    cpu.fp.context.writeFpcar(at);
    cpu.fp.bank.writeS(0, 0x1111_1111);
    try test_run(&cpu, 0xEE30, 0x0A81);
    try std.testing.expectEqual(@as(u32, 0), ram.word(at));
}

/// A Secure lazy context pending at `at` while Non-secure code runs.
fn secureLazy(ram: *fixture.Ram, ts: u1) !test_Cpu {
    var cpu = try fixture.boot(ram);
    const at = fixture.msp_top - 0x88;
    cpu.fp.context.writeFpcar(at);
    cpu.fp.context.fpccr.lspact = 1;
    cpu.fp.context.fpccr.s = 1;
    cpu.fp.context.fpccr.ts = ts;
    cpu.banked.current = .non_secure;
    for (0..32) |i| {
        cpu.fp.bank.writeS(@intCast(i), 0x3F80_0000 + @as(u32, @intCast(i)));
    }
    try test_run(&cpu, 0xEE30, 0x0A81); // vadd.f32 s0, s1, s2
    return cpu;
}

test "a Secure context saved from Non-secure code is cleared before the op runs" {
    var ram: fixture.Ram = .{};
    const cpu = try secureLazy(&ram, 0);
    const at = fixture.msp_top - 0x88;
    try std.testing.expectEqual(@as(u32, 0x3F80_0001), ram.word(at + 4));
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(0)); // 0 + 0
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(15));
    try std.testing.expectEqual(@as(u32, 0x3F80_0010), cpu.fp.bank.readS(16));
}

test "with FPCCR.TS the Secure S16-S31 are saved and cleared too" {
    var ram: fixture.Ram = .{};
    const cpu = try secureLazy(&ram, 1);
    const at = fixture.msp_top - 0x88;
    try std.testing.expectEqual(@as(u32, 0x3F80_0010), ram.word(at + 0x48));
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(16));
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(31));
}

test "Secure gate reopens context when FPCA is set but SFPA is clear" {
    var cpu = fresh();
    cpu.regs.control = test_fpca;
    cpu.fp.context.writeFpdscr(0x00C0_0000);
    cpu.fp.fpscr = @bitCast(@as(u32, 0x8004_0000));
    cpu.fp.vpr = @bitCast(@as(u32, 0x0084_1234));
    cpu.fp.bank.writeS(1, 0x3F80_0000);
    cpu.fp.bank.writeS(2, 0x3F80_0000);
    try test_run(&cpu, 0xEE30, 0x0A81);
    try std.testing.expectEqual(
        test_fpca | chip_root.core.cpu.regs.control_bits.sfpa,
        cpu.regs.control & (test_fpca | chip_root.core.cpu.regs.control_bits.sfpa),
    );
    try std.testing.expectEqual(@as(u32, 1), cpu.fp.context.fpccr.s);
    try std.testing.expectEqual(@as(u32, 0x00C4_0000), cpu.fp.fpscr.bits());
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(cpu.fp.vpr)));
}

const memmap = chip_root.core.memmap;

const usage_handler: u32 = fixture.base + 0x1C0;

const hard_handler: u32 = fixture.base + 0x1E0;

const usgfaultena: u32 = 1 << 18;

const nocp_bit: u32 = 1 << 19;

const forced: u32 = 1 << 30;

/// vadd.f32 s0, s1, s2 at fixture.code, with the FPU off unless `cpacr`
/// grants it, and UsageFault enabled when `usage` is set.
fn faddOn(ram: *fixture.Ram, t_cpacr: u32, usage: bool) !test_Cpu {
    ram.putWord(fixture.base + 3 * 4, hard_handler | 1);
    ram.putWord(fixture.base + 6 * 4, usage_handler | 1);
    if (usage) ram.putWord(memmap.scb.shcsr, usgfaultena);
    ram.putHalf(fixture.code, 0xEE30);
    ram.putHalf(fixture.code + 2, 0x0A81);
    var cpu = try fixture.boot(ram);
    cpu.fp.cpacr = t_cpacr;
    cpu.fp.bank.writeS(1, 0x3F80_0000);
    cpu.fp.bank.writeS(2, 0x3F80_0000);
    return cpu;
}

test "CPACR.CP10 off: an FP op takes UsageFault.NOCP and touches no FP state" {
    var ram: fixture.Ram = .{};
    var cpu = try faddOn(&ram, 0, true);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(usage_handler, cpu.regs.pc);
    try std.testing.expectEqual(nocp_bit, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(fixture.code, ram.word(cpu.regs.sp() + 24));
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_fpca);
}

test "privileged-only CPACR.CP10 refuses unprivileged Thread mode" {
    var ram: fixture.Ram = .{};
    var cpu = try faddOn(&ram, 0x0050_0000, true);
    cpu.regs.control |= 1; // nPRIV
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(usage_handler, cpu.regs.pc);
    try std.testing.expectEqual(nocp_bit, ram.word(memmap.scb.cfsr));
}

test "CPACR.CP10 on: the same op runs" {
    var ram: fixture.Ram = .{};
    var cpu = try faddOn(&ram, chip_root.core.cpu.fpu.cpacr.full_access, true);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x4000_0000), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(@as(u32, 0), ram.word(memmap.scb.cfsr));
}

test "NOCP with USGFAULTENA clear escalates to HardFault with HFSR.FORCED" {
    var ram: fixture.Ram = .{};
    var cpu = try faddOn(&ram, 0, false);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(hard_handler, cpu.regs.pc);
    try std.testing.expectEqual(nocp_bit, ram.word(memmap.scb.cfsr));
    try std.testing.expectEqual(forced, ram.word(memmap.scb.hfsr));
}

test "hideSecure clears Secure VPR after lazy preservation even when FPCA is already set" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    const at = fixture.msp_top - 0x88;
    cpu.fp.context.writeFpcar(at);
    cpu.fp.context.fpccr.lspact = 1;
    cpu.fp.context.fpccr.s = 1;
    cpu.fp.vpr = @bitCast(@as(u32, 0x0084_A55A));
    cpu.regs.control |= test_fpca;
    cpu.banked.current = .non_secure;
    try test_run(&cpu, 0xEE30, 0x0A81); // vadd.f32 s0, s1, s2
    try std.testing.expectEqual(@as(u32, 0x0084_A55A), ram.word(at + 0x44));
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(cpu.fp.vpr)));
}
