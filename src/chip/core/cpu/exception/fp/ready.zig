//! UpdateFPCCR's readiness bits (RA8EMU-621): at a lazy entry the core
//! records, for each fault the deferred push could raise, whether that
//! fault could be taken at the priority the interrupted code ran at
//! (DDI0553 UpdateFPCCR). A lazy push that faults later pends the fault
//! only when its bit says so.
//!
//! HFRDY: the execution priority was above -1. MMRDY, BFRDY, UFRDY and
//! SFRDY: the fault is enabled in SHCSR and its SHPR1 priority would
//! preempt, the same rule fault_route uses to decide escalation. MONRDY:
//! DEMCR.MON_EN is set and the DebugMonitor's SHPR3 priority would
//! preempt. SHCSR and SHPR1 are read as the running state sees them; their
//! Secure/Non-secure banking is the TrustZone lane's.
const std = @import("std");

const active = @import("../active.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const dispatch = @import("../dispatch.zig");
const fault = @import("../fault.zig");
const fault_route = @import("../../../../periph/fault/route.zig");
const Fpccr = @import("../../fpu/context.zig").Fpccr;
const memmap = @import("../../../memmap.zig");

const chip_root = @import("../../../../root.zig");
const fixture = @import("../test_ram.zig");

const mon_en: u32 = 1 << 16;

pub const Ready = struct {
    hf: bool,
    mm: bool,
    bf: bool,
    sf: bool,
    mon: bool,
    uf: bool,
};

/// The readiness of each fault at execution priority `level`.
pub fn ready(shcsr: u32, shpr1: u32, shpr3: u32, demcr: u32, level: i16) Ready {
    const running = fault.running(level);
    const monitor: u8 = @truncate(shpr3);
    return .{
        .hf = level > -1,
        .mm = takes(.mem_manage, shcsr, shpr1, running),
        .bf = takes(.bus_fault, shcsr, shpr1, running),
        .sf = takes(.secure_fault, shcsr, shpr1, running),
        .mon = demcr & mon_en != 0 and if (running) |now| monitor < now else true,
        .uf = takes(.usage_fault, shcsr, shpr1, running),
    };
}

fn takes(which: fault_route.Fault, shcsr: u32, shpr1: u32, running: ?u8) bool {
    return !fault_route.route(which, shcsr, shpr1, running).escalated;
}

/// Copy the readiness at the current execution priority into `fpccr`.
/// Called before the entry raises the priority.
pub fn record(cpu: *const Cpu, fpccr: *Fpccr) void {
    const r = &cpu.regs;
    const level = active.executionPriority(&cpu.active, r.primask, r.basepri, r.faultmask, dispatch.prigroup(cpu.bus));
    const now = ready(
        cpu.bus.readWord(memmap.scb.shcsr) catch 0,
        cpu.bus.readWord(memmap.scb.shpr1) catch 0,
        cpu.bus.readWord(memmap.scb.shpr3) catch 0,
        cpu.bus.readWord(memmap.scb.demcr) catch 0,
        level,
    );
    fpccr.hfrdy = @intFromBool(now.hf);
    fpccr.mmrdy = @intFromBool(now.mm);
    fpccr.bfrdy = @intFromBool(now.bf);
    fpccr.sfrdy = @intFromBool(now.sf);
    fpccr.monrdy = @intFromBool(now.mon);
    fpccr.ufrdy = @intFromBool(now.uf);
}

const fp_ready = @This();

const entry = chip_root.core.cpu.exception.entry;

const test_regs = chip_root.core.cpu.regs;

const test_memmap = chip_root.core.memmap;

const memfaultena: u32 = 1 << 16;

const busfaultena: u32 = 1 << 17;

const usgfaultena: u32 = 1 << 18;

const securefaultena: u32 = 1 << 19;

const all_enabled = memfaultena | busfaultena | usgfaultena | securefaultena;

const test_mon_en: u32 = 1 << 16;

const thread_level: i16 = 256;

test "Thread mode with every fault enabled: every bit is ready" {
    const now = fp_ready.ready(all_enabled, 0, 0, test_mon_en, thread_level);
    try std.testing.expect(now.hf and now.mm and now.bf and now.sf and now.mon and now.uf);
}

test "a disabled fault, or the monitor without MON_EN, is not ready" {
    const now = fp_ready.ready(usgfaultena, 0, 0, 0, thread_level);
    try std.testing.expect(now.hf and now.uf);
    try std.testing.expect(!now.mm and !now.bf and !now.sf and !now.mon);
}

test "a fault whose priority cannot preempt the running level is not ready" {
    // MemManage 0x40, BusFault 0x80, UsageFault 0x20, SecureFault 0x60.
    const shpr1: u32 = 0x6020_8040;
    const now = fp_ready.ready(all_enabled, shpr1, 0x90, test_mon_en, 0x60);
    try std.testing.expect(now.mm and now.uf);
    try std.testing.expect(!now.bf and !now.sf and !now.mon);
}

test "FAULTMASK leaves nothing ready, HardFault included" {
    const now = fp_ready.ready(all_enabled, 0, 0, test_mon_en, -1);
    try std.testing.expect(!now.hf and !now.mm and !now.bf and !now.sf and !now.mon and !now.uf);
}

test "PRIMASK: HardFault is ready, the configurable faults are not" {
    const now = fp_ready.ready(all_enabled, 0, 0, test_mon_en, 0);
    try std.testing.expect(now.hf);
    try std.testing.expect(!now.mm and !now.uf and !now.mon);
}

test "a lazy entry records the readiness the interrupted code had" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, usgfaultena | busfaultena);
    var cpu = try fixture.boot(&ram);
    cpu.regs.control |= test_regs.control_bits.fpca;
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    const fpccr = cpu.fp.context.fpccr;
    try std.testing.expectEqual(@as(u1, 1), fpccr.lspact);
    try std.testing.expectEqual(@as(u1, 1), fpccr.hfrdy);
    try std.testing.expectEqual(@as(u1, 1), fpccr.ufrdy);
    try std.testing.expectEqual(@as(u1, 1), fpccr.bfrdy);
    try std.testing.expectEqual(@as(u1, 0), fpccr.mmrdy);
    try std.testing.expectEqual(@as(u1, 0), fpccr.monrdy);
}

test "an eager entry leaves the readiness bits alone" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, usgfaultena);
    var cpu = try fixture.boot(&ram);
    cpu.fp.context.fpccr.lspen = 0;
    cpu.regs.control |= test_regs.control_bits.fpca;
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.context.fpccr.ufrdy);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.context.fpccr.hfrdy);
}
