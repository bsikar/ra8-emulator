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
pub const invalid_tag: u32 = 0xFFFF_FFFF;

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

pub const FastPageEntry = extern struct {
    tag: u32 = invalid_tag,
    _pad: u32 = 0,
    host: usize = 0,
};

pub const DispatchEntry = extern struct {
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
        const retired = initial_budget - self.budget_left;
        cpu.retired += retired;
        cpu.slots += retired;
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
    pub const retired_delta: u32 = @offsetOf(RuntimeContext, "retired_delta");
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
};

// --- tests ---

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
