//! Register trampoline ABI, fast-page tables, and side-exit runtime context
//! for native x86_64 and AArch64 JIT execution (RA8EMU-1430).
//!
//! Defines the `extern struct` `RuntimeContext` shared with emitted machine
//! code, architectural `Cpu` register sync helpers, and C-ABI memory/fault
//! bridge callbacks.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const regs_mod = @import("../regs.zig");

pub const fast_page_shift: u5 = 12;
pub const fast_page_size: u32 = 1 << fast_page_shift;
pub const fast_page_mask: u32 = fast_page_size - 1;
pub const fast_page_count: usize = 64;
pub const dispatch_count: usize = 4096;
const invalid_tag: u32 = 0xFFFF_FFFF;

pub const ExitReason = enum(u32) {
    none = 0,
    budget_low = 1,
    block_miss = 2,
    fallback = 3,
    fault = 4,
    breakpoint = 5,
    watchpoint = 6,
    self_modifying = 7,
    checkpoint = 8,
};

const FastPageEntry = extern struct {
    tag: u32 = invalid_tag,
    _pad: u32 = 0,
    host: usize = 0,
};

const DispatchEntry = extern struct {
    guest_pc: u32 = invalid_tag,
    _pad: u32 = 0,
    code_ptr: usize = 0,
};

pub const FastPageTable = [fast_page_count]FastPageEntry;
pub const DispatchTable = [dispatch_count]DispatchEntry;

pub const MemReadFn = *const fn (ctx: *RuntimeContext, addr: u32, width: u32) callconv(.c) u64;
pub const MemWriteFn = *const fn (ctx: *RuntimeContext, addr: u32, width: u32, val: u32) callconv(.c) u32;
pub const MveExecFn = *const fn (ctx: *RuntimeContext, hw1: u32, hw2: u32, kind: u32) callconv(.c) u32;
pub const EnterFn = *const fn (ctx: *RuntimeContext, entry_code: usize) callconv(.c) void;

/// Fixed-layout C-ABI runtime state passed to emitted native code in `rbx`
/// (x86_64) or `x19` (AArch64).
pub const RuntimeContext = extern struct {
    regs: [16]u32 = @splat(0),
    xpsr: u32 = 0,
    sp_limit: u32 = 0,
    sp_low_water: u32 = regs_mod.never_low,
    exit_reason: u32 = 0,
    exit_pc: u32 = 0,
    exit_addr: u32 = 0,
    budget_left: u64 = 0,
    retired_delta: u64 = 0,
    cpu_ptr: usize = 0,
    engine_ptr: usize = 0,
    fast_read_ptr: usize = 0,
    fast_write_ptr: usize = 0,
    dispatch_ptr: usize = 0,
    fp_bank_ptr: usize = 0,
    mem_read_fn: usize = 0,
    mem_write_fn: usize = 0,
    mve_exec_fn: usize = 0,
    exit_stub_ptr: usize = 0,
    mve_fast_ok: u32 = 0,
    sp_check_enabled: u32 = 0,
    /// Deferred SMC flag for multi-store PUSH instructions (RA8EMU-1638).
    push_smc: u32 = 0,
    /// Staging buffer for atomic POP loads prior to register commit (RA8EMU-1638).
    pop_stage: [16]u32 = @splat(0),

    pub fn syncFromCpu(self: *RuntimeContext, cpu: *Cpu, budget: u64) void {
        @memcpy(self.regs[0..13], &cpu.regs.low);
        self.regs[13] = cpu.regs.sp();
        self.regs[14] = cpu.regs.lr;
        self.regs[15] = cpu.regs.pc;
        self.xpsr = cpu.regs.xpsr;
        self.sp_limit = cpu.regs.spLimit();
        self.sp_low_water = if (cpu.regs.usesPsp()) cpu.regs.low_psp else cpu.regs.low_msp;
        self.exit_reason = @backingInt(ExitReason.none);
        self.exit_pc = cpu.regs.pc;
        self.exit_addr = 0;
        self.budget_left = budget;
        self.retired_delta = 0;
        self.cpu_ptr = @intFromPtr(cpu);
        self.fp_bank_ptr = @intFromPtr(&cpu.fp.bank.s[0]);
        self.sp_check_enabled = @intFromBool(self.sp_limit != 0);
        self.mve_fast_ok = @intFromBool(mveFastEligible(cpu));
    }

    pub fn syncToCpu(self: *const RuntimeContext, cpu: *Cpu, initial_budget: u64) u64 {
        @memcpy(&cpu.regs.low, self.regs[0..13]);
        const sp_aligned = self.regs[13] & ~@as(u32, 3);
        if (cpu.regs.usesPsp()) {
            cpu.regs.psp = sp_aligned;
            cpu.regs.low_psp = @min(cpu.regs.low_psp, self.sp_low_water);
        } else {
            cpu.regs.msp = sp_aligned;
            cpu.regs.low_msp = @min(cpu.regs.low_msp, self.sp_low_water);
        }
        cpu.regs.lr = self.regs[14];
        cpu.regs.pc = self.regs[15];
        cpu.regs.xpsr = self.xpsr;
        const retired = initial_budget -| self.budget_left;
        cpu.retired +|= retired;
        cpu.slots +|= retired;
        return retired;
    }

    pub fn reason(self: *const RuntimeContext) ExitReason {
        return std.enums.fromInt(ExitReason, self.exit_reason) orelse .fault;
    }
};

/// Fast unpredicated MVE execution is legal only when CP10/11 are full-access,
/// VPR has no active VPT predicate mask, lazy FP preservation is inactive, and
/// ECI is zero.
pub fn mveFastEligible(cpu: *const Cpu) bool {
    const cp_bits = (cpu.fp.cpacr >> 20) & 0xF;
    if (cp_bits != 0xF) return false;
    if (cpu.fp.vpr.mask01 != 0 or cpu.fp.vpr.mask23 != 0) return false;
    if (cpu.fp.context.fpccr.lspact != 0) return false;
    if (cpu.fp.context.fpccr.aspen != 0 and (cpu.regs.control & regs_mod.control_bits.fpca) == 0) return false;
    if ((cpu.regs.xpsr & ((0x3 << 25) | (0x3F << 10))) != 0) return false;
    return true;
}

/// Dispatch hash avoiding 2048-byte direct-mapped alias strides (`alu_conflict`).
pub inline fn dispatchIndex(pc: u32) usize {
    return @intCast(((pc >> 1) ^ (pc >> 11)) & (dispatch_count - 1));
}

pub fn clearFastPages(table: *FastPageTable) void {
    for (table) |*slot| {
        slot.tag = invalid_tag;
        slot.host = 0;
    }
}

pub fn invalidateFastPage(table: *FastPageTable, addr: u32) void {
    const page = addr & ~fast_page_mask;
    const idx: usize = (page >> fast_page_shift) & (fast_page_count - 1);
    if (table[idx].tag == page) {
        table[idx].tag = invalid_tag;
        table[idx].host = 0;
    }
}

pub fn clearDispatch(table: *DispatchTable) void {
    for (table) |*slot| {
        slot.guest_pc = invalid_tag;
        slot.code_ptr = 0;
    }
}

/// Comptime-verified byte offsets into `RuntimeContext` for native emitters.
pub const offsets = struct {
    pub const regs: u32 = @offsetOf(RuntimeContext, "regs");
    pub const xpsr: u32 = @offsetOf(RuntimeContext, "xpsr");
    pub const sp_limit: u32 = @offsetOf(RuntimeContext, "sp_limit");
    pub const sp_low_water: u32 = @offsetOf(RuntimeContext, "sp_low_water");
    pub const exit_reason: u32 = @offsetOf(RuntimeContext, "exit_reason");
    pub const exit_pc: u32 = @offsetOf(RuntimeContext, "exit_pc");
    pub const exit_addr: u32 = @offsetOf(RuntimeContext, "exit_addr");
    pub const budget_left: u32 = @offsetOf(RuntimeContext, "budget_left");
    const retired_delta: u32 = @offsetOf(RuntimeContext, "retired_delta");
    pub const fast_read_ptr: u32 = @offsetOf(RuntimeContext, "fast_read_ptr");
    pub const fast_write_ptr: u32 = @offsetOf(RuntimeContext, "fast_write_ptr");
    pub const dispatch_ptr: u32 = @offsetOf(RuntimeContext, "dispatch_ptr");
    pub const fp_bank_ptr: u32 = @offsetOf(RuntimeContext, "fp_bank_ptr");
    pub const mem_read_fn: u32 = @offsetOf(RuntimeContext, "mem_read_fn");
    pub const mem_write_fn: u32 = @offsetOf(RuntimeContext, "mem_write_fn");
    pub const mve_exec_fn: u32 = @offsetOf(RuntimeContext, "mve_exec_fn");
    pub const exit_stub_ptr: u32 = @offsetOf(RuntimeContext, "exit_stub_ptr");
    pub const mve_fast_ok: u32 = @offsetOf(RuntimeContext, "mve_fast_ok");
    pub const sp_check_enabled: u32 = @offsetOf(RuntimeContext, "sp_check_enabled");
    pub const push_smc: u32 = @offsetOf(RuntimeContext, "push_smc");
    pub const pop_stage: u32 = @offsetOf(RuntimeContext, "pop_stage");
};

test "RuntimeContext ABI layout and dispatch hash avoid 2048-byte stride collision" {
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(FastPageEntry));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(DispatchEntry));
    try std.testing.expectEqual(@as(u32, 0), offsets.regs);
    try std.testing.expectEqual(@as(u32, 64), offsets.xpsr);

    const a = dispatchIndex(0x0200_0100);
    const b = dispatchIndex(0x0200_0900);
    const c = dispatchIndex(0x0200_1100);
    try std.testing.expect(a != b and b != c and a != c);
}

test "trampoline syncFromCpu and syncToCpu round-trip MSP and PSP, alignment, and low-water" {
    var ram: test_ram.Ram = .{};
    var cpu = try test_ram.boot(&ram);
    cpu.regs.set(0, 0xAAAA_1111);
    cpu.regs.set(12, 0xBBBB_2222);
    cpu.regs.lr = 0x2000_0105;
    cpu.regs.msplim = 0x2000_0100;
    cpu.regs.control |= regs_mod.control_bits.fpca;

    var ctx: RuntimeContext = .{};
    ctx.syncFromCpu(&cpu, 100);
    try std.testing.expectEqual(@as(u32, 0xAAAA_1111), ctx.regs[0]);
    try std.testing.expectEqual(@as(u32, 0xBBBB_2222), ctx.regs[12]);
    try std.testing.expectEqual(@as(u32, 1), ctx.sp_check_enabled);
    try std.testing.expectEqual(@as(u32, 1), ctx.mve_fast_ok);
    try std.testing.expectEqual(@as(u64, 100), ctx.budget_left);

    // Mutate registers, unaligned SP, low-water, and budget; verify syncToCpu aligns SP and tracks retired.
    ctx.regs[0] = 0xCAFE_BABE;
    ctx.regs[13] = test_ram.msp_top - 13; // unaligned -> aligned down to -16
    ctx.sp_low_water = test_ram.msp_top - 32;
    ctx.budget_left = 75;
    const retired = ctx.syncToCpu(&cpu, 100);
    try std.testing.expectEqual(@as(u64, 25), retired);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), cpu.regs.low[0]);
    try std.testing.expectEqual((test_ram.msp_top - 13) & ~@as(u32, 3), cpu.regs.msp);
    try std.testing.expectEqual(test_ram.msp_top - 32, cpu.regs.low_msp);
    try std.testing.expectEqual(@as(u64, 25), cpu.retired);

    // Switch to Thread mode with PSP active.
    cpu.regs.control |= regs_mod.control_bits.spsel;
    cpu.regs.psp = test_ram.psp_top;
    cpu.regs.psplim = 0;
    ctx.syncFromCpu(&cpu, 10);
    try std.testing.expectEqual(@as(u32, 0), ctx.sp_check_enabled);
    ctx.regs[13] = test_ram.psp_top - 7;
    ctx.sp_low_water = test_ram.psp_top - 16;
    ctx.budget_left = 6;
    _ = ctx.syncToCpu(&cpu, 10);
    try std.testing.expectEqual((test_ram.psp_top - 7) & ~@as(u32, 3), cpu.regs.psp);
    try std.testing.expectEqual(test_ram.psp_top - 16, cpu.regs.low_psp);
}

test "trampoline syncToCpu saturates on budget_left > initial_budget and reason maps unknown to fault" {
    var ram: test_ram.Ram = .{};
    var cpu = try test_ram.boot(&ram);
    var ctx: RuntimeContext = .{};
    ctx.syncFromCpu(&cpu, 10);
    ctx.budget_left = 50; // greater than initial_budget=10
    try std.testing.expectEqual(@as(u64, 0), ctx.syncToCpu(&cpu, 10));
    try std.testing.expectEqual(@as(u64, 0), cpu.retired);

    ctx.exit_reason = @backingInt(ExitReason.checkpoint);
    try std.testing.expectEqual(ExitReason.checkpoint, ctx.reason());
    ctx.exit_reason = 999;
    try std.testing.expectEqual(ExitReason.fault, ctx.reason());
}

test "trampoline mveFastEligible checks CPACR, VPR masks, LSPACT, ASPEN/FPCA, and xPSR IT/ECI" {
    var ram: test_ram.Ram = .{};
    var cpu = try test_ram.boot(&ram);
    // Reset default ASPEN=1 with FPCA=0 is ineligible until FPCA is set.
    try std.testing.expect(!mveFastEligible(&cpu));
    cpu.regs.control |= regs_mod.control_bits.fpca;
    try std.testing.expect(mveFastEligible(&cpu));

    cpu.fp.cpacr = 0x0050_0000;
    try std.testing.expect(!mveFastEligible(&cpu));
    cpu.fp.cpacr = 0x00F0_0000;

    cpu.fp.vpr.mask01 = 1;
    try std.testing.expect(!mveFastEligible(&cpu));
    cpu.fp.vpr.mask01 = 0;

    cpu.fp.context.fpccr.lspact = 1;
    try std.testing.expect(!mveFastEligible(&cpu));
    cpu.fp.context.fpccr.lspact = 0;

    cpu.fp.context.fpccr.aspen = 1;
    cpu.regs.control &= ~regs_mod.control_bits.fpca;
    try std.testing.expect(!mveFastEligible(&cpu));
    cpu.regs.control |= regs_mod.control_bits.fpca;
    try std.testing.expect(mveFastEligible(&cpu));

    cpu.regs.xpsr |= (1 << 10);
    try std.testing.expect(!mveFastEligible(&cpu));
}

test "trampoline clearFastPages, invalidateFastPage, and clearDispatch manage tags cleanly" {
    var pages: FastPageTable = undefined;
    clearFastPages(&pages);
    for (pages) |slot| {
        try std.testing.expectEqual(invalid_tag, slot.tag);
        try std.testing.expectEqual(@as(usize, 0), slot.host);
    }

    const addr: u32 = 0x2000_3456;
    const page = addr & ~fast_page_mask;
    const idx: usize = (page >> fast_page_shift) & (fast_page_count - 1);
    pages[idx] = .{ .tag = page, .host = 0x1234 };

    // Invalidating an unrelated page at the same slot index preserves the existing entry.
    invalidateFastPage(&pages, addr + @as(u32, fast_page_count) * fast_page_size);
    try std.testing.expectEqual(page, pages[idx].tag);

    // Invalidating the matching page clears both tag and host pointer.
    invalidateFastPage(&pages, addr);
    try std.testing.expectEqual(invalid_tag, pages[idx].tag);
    try std.testing.expectEqual(@as(usize, 0), pages[idx].host);

    var disp: DispatchTable = undefined;
    disp[7] = .{ .guest_pc = 0x0200_0010, .code_ptr = 0x5678 };
    clearDispatch(&disp);
    try std.testing.expectEqual(invalid_tag, disp[7].guest_pc);
    try std.testing.expectEqual(@as(usize, 0), disp[7].code_ptr);
}

const test_ram = @import("../exception/test_ram.zig");
