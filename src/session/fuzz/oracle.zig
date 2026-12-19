//! Crash and fault oracle detectors for firmware fuzzing (RA8EMU-1440).
//!
//! Detects HardFault, MemManage, BusFault, UsageFault, SecureFault, MPU
//! violations, stack overflows (MSPLIM/PSPLIM/STKOF/guard), WDT/IWDT resets,
//! and hangs/timeouts using public CPU, SCB, MPU, and watchdog state.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const memmap = @import("ra8_chip").core.memmap;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

pub const CrashKind = enum(u16) {
    hard_fault = 1,
    mem_manage = 2,
    bus_fault = 3,
    usage_fault = 4,
    secure_fault = 5,
    mpu_violation = 6,
    stack_overflow = 7,
    wdt_reset = 8,
    hang = 9,
    breakpoint = 10,

    pub fn name(self: CrashKind) []const u8 {
        return switch (self) {
            .hard_fault => "HardFault",
            .mem_manage => "MemManage",
            .bus_fault => "BusFault",
            .usage_fault => "UsageFault",
            .secure_fault => "SecureFault",
            .mpu_violation => "MpuViolation",
            .stack_overflow => "StackOverflow",
            .wdt_reset => "WdtReset",
            .hang => "Hang",
            .breakpoint => "Breakpoint",
        };
    }
};

pub const Config = struct {
    /// Optional software stack lower guard address.
    sp_min: ?u32 = null,
    /// Treat exhausting the per-iteration instruction budget as a hang crash.
    detect_hang: bool = false,
    /// Treat BKPT instructions (e.g. firmware assert) as crashes.
    treat_bkpt_as_crash: bool = false,
};

/// Baseline counters captured at the golden snapshot before each fuzz iteration.
pub const Baseline = struct {
    mpu_violations: u64 = 0,
    wdt_underflows: u32 = 0,
    iwdt_underflows: u32 = 0,
    secure_faults: u32 = 0,
    cfsr: u32 = 0,
    hfsr: u32 = 0,
};

/// Architectural context captured when an oracle fires.
pub const CrashInfo = struct {
    kind: CrashKind,
    pc: u32,
    lr: u32,
    sp: u32,
    cfsr: u32 = 0,
    hfsr: u32 = 0,
    mmfar: u32 = 0,
    bfar: u32 = 0,
    fault_addr: u32 = 0,
    instructions_run: u64 = 0,
    call_stack: [8]u32 = @splat(0),
    call_stack_len: u8 = 0,
};

const ScbFaults = struct {
    cfsr: u32 = 0,
    hfsr: u32 = 0,
    mmfar: u32 = 0,
    bfar: u32 = 0,
};

const cfsr_mmfsr_mask: u32 = 0x0000_00FF;
const cfsr_bfsr_mask: u32 = 0x0000_FF00;
const cfsr_ufsr_mask: u32 = 0xFFFF_0000;
const cfsr_stkof_bit: u32 = 1 << 20;
const cfsr_mm_viol_mask: u32 = 0x0000_0003; // IACCVIOL | DACCVIOL
const hfsr_fault_mask: u32 = 0xC000_0002; // DEBUGEVT | FORCED | VECTTBL

pub fn captureBaseline(cpu: *const cpu_mod.Cpu, store: *const Store, board: *const Board) Baseline {
    const scb = readScbFaults(store);
    return .{
        .mpu_violations = board.guard.latch.violations,
        .wdt_underflows = board.watchdog.underflows,
        .iwdt_underflows = board.heartbeat.underflows,
        .secure_faults = cpu.secure_faults,
        .cfsr = scb.cfsr,
        .hfsr = scb.hfsr,
    };
}

/// Inspect CPU, SCB, MPU, stack pointer, and watchdog state for any crash.
pub fn inspect(
    cfg: Config,
    baseline: Baseline,
    cpu: *const cpu_mod.Cpu,
    store: *const Store,
    board: *const Board,
    stop: ?cpu_mod.Stop,
    instructions_run: u64,
    budget_exhausted: bool,
) ?CrashInfo {
    const scb = readScbFaults(store);
    if (classifyStop(cfg, stop)) |hit| {
        return makeInfo(hit.kind, hit.addr, cpu, scb, instructions_run);
    }
    if (board.guard.latch.violations > baseline.mpu_violations) {
        return makeInfo(.mpu_violation, scb.mmfar, cpu, scb, instructions_run);
    }
    if (board.watchdog.underflows > baseline.wdt_underflows or
        board.heartbeat.underflows > baseline.iwdt_underflows)
    {
        return makeInfo(.wdt_reset, cpu.regs.pc, cpu, scb, instructions_run);
    }
    if (cpu.secure_faults > baseline.secure_faults) {
        return makeInfo(.secure_fault, cpu.regs.pc, cpu, scb, instructions_run);
    }
    if (classifyScb(scb, baseline)) |hit| {
        return makeInfo(hit.kind, hit.addr, cpu, scb, instructions_run);
    }
    if (classifyActiveException(cpu)) |kind| {
        return makeInfo(kind, cpu.regs.pc, cpu, scb, instructions_run);
    }
    if (checkStackOverflow(cfg, cpu)) {
        return makeInfo(.stack_overflow, cpu.regs.sp(), cpu, scb, instructions_run);
    }
    if (budget_exhausted and cfg.detect_hang) {
        return makeInfo(.hang, cpu.regs.pc, cpu, scb, instructions_run);
    }
    return null;
}

const Hit = struct { kind: CrashKind, addr: u32 };

fn classifyStop(cfg: Config, stop: ?cpu_mod.Stop) ?Hit {
    const s = stop orelse return null;
    return switch (s) {
        .count => null,
        .stack_overflow => |addr| .{ .kind = .stack_overflow, .addr = addr },
        .bus_fault => |addr| .{ .kind = .bus_fault, .addr = addr },
        .invalid_state, .invalid_return, .unaligned => |addr| .{ .kind = .usage_fault, .addr = addr },
        .unknown => .{ .kind = .usage_fault, .addr = 0 },
        .breakpoint => |addr| if (cfg.treat_bkpt_as_crash) .{ .kind = .breakpoint, .addr = addr } else null,
    };
}

fn classifyScb(scb: ScbFaults, baseline: Baseline) ?Hit {
    const new_cfsr = scb.cfsr & ~baseline.cfsr;
    if (new_cfsr & cfsr_stkof_bit != 0) {
        return .{ .kind = .stack_overflow, .addr = 0 };
    }
    if (new_cfsr & cfsr_mm_viol_mask != 0) {
        return .{ .kind = .mpu_violation, .addr = scb.mmfar };
    }
    if (new_cfsr & cfsr_mmfsr_mask != 0) {
        return .{ .kind = .mem_manage, .addr = scb.mmfar };
    }
    if (new_cfsr & cfsr_bfsr_mask != 0) {
        return .{ .kind = .bus_fault, .addr = scb.bfar };
    }
    if (new_cfsr & cfsr_ufsr_mask != 0) {
        return .{ .kind = .usage_fault, .addr = 0 };
    }
    const new_hfsr = (scb.hfsr & ~baseline.hfsr) & hfsr_fault_mask;
    if (new_hfsr != 0) {
        return .{ .kind = .hard_fault, .addr = 0 };
    }
    return null;
}

fn classifyActiveException(cpu: *const cpu_mod.Cpu) ?CrashKind {
    const active = cpu.active.running() orelse return null;
    return switch (active.number) {
        3 => .hard_fault,
        4 => .mem_manage,
        5 => .bus_fault,
        6 => .usage_fault,
        7 => .secure_fault,
        else => null,
    };
}

fn checkStackOverflow(cfg: Config, cpu: *const cpu_mod.Cpu) bool {
    const sp = cpu.regs.sp();
    if (cfg.sp_min) |limit| {
        if (sp != 0 and sp < limit) return true;
    }
    const active_lim = if (!cpu.regs.handlerMode() and (cpu.regs.control & 2 != 0))
        cpu.regs.psplim
    else
        cpu.regs.msplim;
    return active_lim != 0 and sp < active_lim;
}

fn makeInfo(
    kind: CrashKind,
    fault_addr: u32,
    cpu: *const cpu_mod.Cpu,
    scb: ScbFaults,
    instructions_run: u64,
) CrashInfo {
    var info: CrashInfo = .{
        .kind = kind,
        .pc = cpu.regs.pc,
        .lr = cpu.regs.lr,
        .sp = cpu.regs.sp(),
        .cfsr = scb.cfsr,
        .hfsr = scb.hfsr,
        .mmfar = scb.mmfar,
        .bfar = scb.bfar,
        .fault_addr = if (fault_addr != 0) fault_addr else cpu.regs.pc,
        .instructions_run = instructions_run,
    };
    info.call_stack[0] = cpu.regs.pc;
    info.call_stack_len = 1;
    if (cpu.regs.lr != 0 and cpu.regs.lr != cpu.regs.pc) {
        info.call_stack[1] = cpu.regs.lr;
        info.call_stack_len = 2;
    }
    return info;
}

fn readScbFaults(store: *const Store) ScbFaults {
    return .{
        .cfsr = readWord(store, memmap.scb.cfsr),
        .hfsr = readWord(store, memmap.scb.hfsr),
        .mmfar = readWord(store, memmap.scb.mmfar),
        .bfar = readWord(store, memmap.scb.bfar),
    };
}

fn readWord(store: *const Store, addr: u32) u32 {
    var bytes: [4]u8 = @splat(0);
    if (store.span(addr, 4)) |slice| {
        @memcpy(&bytes, slice);
        return std.mem.readInt(u32, &bytes, .little);
    }
    return 0;
}

// --- tests ---

test "classifyStop and classifyScb identify fault classes accurately" {
    const b: Baseline = .{};
    const cfg: Config = .{ .treat_bkpt_as_crash = true };
    try std.testing.expectEqual(CrashKind.bus_fault, classifyStop(cfg, .{ .bus_fault = 0xDEAD }).?.kind);
    try std.testing.expectEqual(CrashKind.stack_overflow, classifyStop(cfg, .{ .stack_overflow = 0x2000 }).?.kind);
    try std.testing.expectEqual(CrashKind.breakpoint, classifyStop(cfg, .{ .breakpoint = 0x100 }).?.kind);

    try std.testing.expectEqual(CrashKind.stack_overflow, classifyScb(.{ .cfsr = cfsr_stkof_bit }, b).?.kind);
    try std.testing.expectEqual(CrashKind.mpu_violation, classifyScb(.{ .cfsr = 0x02, .mmfar = 0x4000 }, b).?.kind);
    try std.testing.expectEqual(CrashKind.bus_fault, classifyScb(.{ .cfsr = 0x0400, .bfar = 0x5000 }, b).?.kind);
    try std.testing.expectEqual(CrashKind.usage_fault, classifyScb(.{ .cfsr = 0x0001_0000 }, b).?.kind);
    try std.testing.expectEqual(CrashKind.hard_fault, classifyScb(.{ .hfsr = 0x4000_0000 }, b).?.kind);
    try std.testing.expectEqual(@as(?Hit, null), classifyScb(.{}, b));
}
