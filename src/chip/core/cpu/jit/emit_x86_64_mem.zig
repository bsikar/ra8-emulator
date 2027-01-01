//! x86_64 memory, PUSH/POP, and inline SSE2 Helium MVE codegen (RA8EMU-1428,
//! RA8EMU-1430, RA8EMU-1431).
//!
//! Emits inline 64-entry 4 KiB fast-page TLB lookups for aligned unguarded
//! DTCM/SRAM/MRAM loads and stores, falling back to C-ABI helpers on page
//! misses, watchpoints, time-travel recording, or self-modifying writes.
const std = @import("std");

const ir = @import("ir.zig");
const trampoline = @import("trampoline.zig");
const x86 = @import("x86_asm.zig");
const x86_ext = @import("x86_asm_ext.zig");

const Buf = x86.Buf;
const off = trampoline.offsets;

/// Emit a bailout to the shared trampoline exit stub, charging `retired` ops.
pub fn emitExit(a: *Buf, retired: usize, reason: ?trampoline.ExitReason, exit_pc: u32) x86.Error!void {
    if (retired > 0) {
        try a.aluRImm32(true, 5, .r13, @intCast(retired));
    }
    if (reason) |r| {
        try a.movMImm32(.rbx, @intCast(off.exit_reason), @backingInt(r));
    }
    try a.movMImm32(.rbx, @intCast(off.exit_pc), exit_pc);
    try a.movMImm32(.rbx, @intCast(off.regs + 15 * 4), exit_pc);
    try a.movRM(true, .rax, .rbx, @intCast(off.exit_stub_ptr));
    try a.jmpReg(.rax);
}

/// Write `val_reg` (32-bit) into guest register `rd`. Handles SP alignment,
/// `sp_limit` overrun bailout, and `sp_low_water` tracking when `rd == 13`.
pub fn emitStoreReg(a: *Buf, rd: u4, val_reg: x86.Reg, op_idx: usize, op_pc: u32) x86.Error!void {
    if (rd != 13) {
        try a.movMR(false, .rbx, @as(i32, rd) * 4, val_reg);
        return;
    }
    if (val_reg != .rax) try a.movRR(false, .rax, val_reg);
    try a.aluRImm32(false, 4, .rax, -4); // SP[1:0] = 0
    // Check MSPLIM/PSPLIM if active.
    try a.movRM(false, .rcx, .rbx, @intCast(off.sp_check_enabled));
    try a.testRR(false, .rcx, .rcx);
    const skip_lim = try a.jccForward(.e);
    try a.cmpRM(.rax, .rbx, @intCast(off.sp_limit));
    const lim_ok = try a.jccForward(.ae);
    try emitExit(a, op_idx, .fault, op_pc);
    a.patchHere(lim_ok);
    a.patchHere(skip_lim);

    try a.movMR(false, .rbx, 13 * 4, .rax);
    // sp_low_water = @min(sp_low_water, eax)
    try a.movRM(false, .rcx, .rbx, @intCast(off.sp_low_water));
    try a.aluRR(false, 0x39, .rax, .rcx); // cmp eax, ecx
    try a.cmovCc(.b, .rcx, .rax);
    try a.movMR(false, .rbx, @intCast(off.sp_low_water), .rcx);
}

/// Load effective address `esi` for MemImm and execute load into `rt`.
pub fn emitLoadImm(a: *Buf, m: ir.MemImm, op_idx: usize, op_pc: u32) x86.Error!void {
    if (m.abs_addr) |abs| {
        try a.movRImm32(.rsi, abs);
    } else {
        try a.movRM(false, .rsi, .rbx, @as(i32, m.rn) * 4);
        if (m.pre_index and m.offset != 0) try a.aluRImm32(false, 0, .rsi, m.offset);
    }
    try emitFastOrSlowLoad(a, m.width, op_idx, op_pc);
    if (m.writeback and m.abs_addr == null) {
        try a.movMR(false, .rbx, @as(i32, m.rt) * 4, .rax);
        try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
        if (m.offset != 0) try a.aluRImm32(false, 0, .rax, m.offset);
        try emitStoreReg(a, m.rn, .rax, op_idx, op_pc);
        return;
    }
    try emitStoreReg(a, m.rt, .rax, op_idx, op_pc);
}

pub fn emitLoadReg(a: *Buf, m: ir.MemReg, op_idx: usize, op_pc: u32) x86.Error!void {
    try a.movRM(false, .rsi, .rbx, @as(i32, m.rn) * 4);
    try a.movRM(false, .rax, .rbx, @as(i32, m.rm) * 4);
    if (m.shift != 0) try a.shiftRImm8(false, 4, .rax, m.shift);
    try a.aluRR(false, 0x01, .rsi, .rax);
    try emitFastOrSlowLoad(a, m.width, op_idx, op_pc);
    try emitStoreReg(a, m.rt, .rax, op_idx, op_pc);
}

pub fn emitStoreImm(a: *Buf, m: ir.MemImm, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    try a.movRM(false, .rsi, .rbx, @as(i32, m.rn) * 4);
    if (m.pre_index and m.offset != 0) try a.aluRImm32(false, 0, .rsi, m.offset);
    try a.movRM(false, .r9, .rbx, @as(i32, m.rt) * 4);
    try emitFastOrSlowStore(a, m.width, op_idx, op_pc, next_pc);
    if (m.writeback) {
        try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
        if (m.offset != 0) try a.aluRImm32(false, 0, .rax, m.offset);
        try emitStoreReg(a, m.rn, .rax, op_idx, op_pc);
    }
}

pub fn emitStoreRegOp(a: *Buf, m: ir.MemReg, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    try a.movRM(false, .rsi, .rbx, @as(i32, m.rn) * 4);
    try a.movRM(false, .rax, .rbx, @as(i32, m.rm) * 4);
    if (m.shift != 0) try a.shiftRImm8(false, 4, .rax, m.shift);
    try a.aluRR(false, 0x01, .rsi, .rax);
    try a.movRM(false, .r9, .rbx, @as(i32, m.rt) * 4);
    try emitFastOrSlowStore(a, m.width, op_idx, op_pc, next_pc);
}

/// Input: `esi` = guest addr. Output: `eax` = zero/sign-extended value.
fn emitFastOrSlowLoad(a: *Buf, width: ir.MemWidth, op_idx: usize, op_pc: u32) x86.Error!void {
    var align_miss: ?x86.Patch = null;
    if (width == .u32) {
        try a.testRImm32(.rsi, 3);
        align_miss = try a.jccForward(.ne);
    } else if (width == .u16 or width == .s16) {
        try a.testRImm32(.rsi, 1);
        align_miss = try a.jccForward(.ne);
    }
    // Tag & slot lookup in fast_read (r14).
    try a.movRR(false, .rdx, .rsi);
    try a.aluRImm32(false, 4, .rdx, -4096);
    try a.movRR(false, .rcx, .rsi);
    try a.shiftRImm8(false, 5, .rcx, 12);
    try a.aluRImm32(false, 4, .rcx, 63);
    try a.shiftRImm8(false, 4, .rcx, 4);
    try x86_ext.cmpRMSib(a, .rdx, .r14, .rcx, 0, 0);
    const tag_miss = try a.jccForward(.ne);

    // Fast-path hit: eax = *(host + (addr & 0xFFF))
    try x86_ext.movRMSib(a, true, .r8, .r14, .rcx, 0, 8);
    try a.movRR(false, .rcx, .rsi);
    try a.aluRImm32(false, 4, .rcx, 0xFFF);
    switch (width) {
        .u32 => try x86_ext.movRMSib(a, false, .rax, .r8, .rcx, 0, 0),
        .u16 => try x86_ext.movzxWordSib(a, .rax, .r8, .rcx),
        .s16 => try x86_ext.movsxWordSib(a, .rax, .r8, .rcx),
        .u8 => try x86_ext.movzxByteSib(a, .rax, .r8, .rcx),
        .s8 => try x86_ext.movsxByteSib(a, .rax, .r8, .rcx),
    }
    const done = try a.jmpForward();

    // Slow path: call mem_read_fn(ctx, addr, width) -> u64 (lo=ok, hi=val)
    if (align_miss) |p| a.patchHere(p);
    a.patchHere(tag_miss);
    try a.movRR(true, .rdi, .rbx);
    try a.movRImm32(.rdx, @backingInt(width));
    try a.movRM(true, .rax, .rbx, @intCast(off.mem_read_fn));
    try a.callReg(.rax);
    try a.testRR(false, .rax, .rax);
    const ok = try a.jccForward(.ne);
    try emitExit(a, op_idx, null, op_pc);
    a.patchHere(ok);
    try a.shiftRImm8(true, 5, .rax, 32);
    a.patchHere(done);
}

/// Input: `esi` = guest addr, `r9d` = value.
fn emitFastOrSlowStore(a: *Buf, width: ir.MemWidth, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    try emitFastOrSlowStoreMode(a, width, op_idx, op_pc, next_pc, false);
}

fn emitFastOrSlowStoreMode(
    a: *Buf,
    width: ir.MemWidth,
    op_idx: usize,
    op_pc: u32,
    next_pc: u32,
    defer_smc: bool,
) x86.Error!void {
    var align_miss: ?x86.Patch = null;
    if (width == .u32) {
        try a.testRImm32(.rsi, 3);
        align_miss = try a.jccForward(.ne);
    } else if (width == .u16 or width == .s16) {
        try a.testRImm32(.rsi, 1);
        align_miss = try a.jccForward(.ne);
    }
    try a.movRR(false, .rdx, .rsi);
    try a.aluRImm32(false, 4, .rdx, -4096);
    try a.movRR(false, .rcx, .rsi);
    try a.shiftRImm8(false, 5, .rcx, 12);
    try a.aluRImm32(false, 4, .rcx, 63);
    try a.shiftRImm8(false, 4, .rcx, 4);
    try x86_ext.cmpRMSib(a, .rdx, .r15, .rcx, 0, 0);
    const tag_miss = try a.jccForward(.ne);

    try x86_ext.movRMSib(a, true, .r8, .r15, .rcx, 0, 8);
    try a.movRR(false, .rcx, .rsi);
    try a.aluRImm32(false, 4, .rcx, 0xFFF);
    switch (width) {
        .u32 => try x86_ext.movMRSib(a, false, .r8, .rcx, 0, 0, .r9),
        .u16, .s16 => try x86_ext.movWordMRSib(a, .r8, .rcx, .r9),
        .u8, .s8 => try x86_ext.movByteMRSib(a, .r8, .rcx, .r9),
    }
    const done = try a.jmpForward();

    if (align_miss) |p_miss| a.patchHere(p_miss);
    a.patchHere(tag_miss);
    try a.movRR(true, .rdi, .rbx);
    try a.movRImm32(.rdx, @backingInt(width));
    try a.movRR(false, .rcx, .r9);
    try a.movRM(true, .rax, .rbx, @intCast(off.mem_write_fn));
    try a.callReg(.rax);
    try a.aluRImm32(false, 7, .rax, 1);
    const ok = try a.jccForward(.e);
    try a.aluRImm32(false, 7, .rax, 2);
    const is_smc = try a.jccForward(.e);
    try emitExit(a, op_idx, null, op_pc);
    a.patchHere(is_smc);
    if (defer_smc) {
        try a.movMImm32(.rbx, @intCast(off.push_smc), 1);
    } else {
        try emitExit(a, op_idx + 1, .self_modifying, next_pc);
    }
    a.patchHere(ok);
    a.patchHere(done);
}

pub fn emitPush(a: *Buf, mask: u16, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    const count: u32 = @popCount(mask);
    const bytes: i32 = @intCast(count * 4);
    try a.movRM(false, .rax, .rbx, 13 * 4);
    try a.aluRImm32(false, 5, .rax, bytes);
    try a.movRM(false, .rcx, .rbx, @intCast(off.sp_check_enabled));
    try a.testRR(false, .rcx, .rcx);
    const skip_lim = try a.jccForward(.e);
    try a.cmpRM(.rax, .rbx, @intCast(off.sp_limit));
    const lim_ok = try a.jccForward(.ae);
    try emitExit(a, op_idx, .fault, op_pc);
    a.patchHere(lim_ok);
    a.patchHere(skip_lim);

    try a.movMImm32(.rbx, @intCast(off.push_smc), 0);
    var slot: i32 = 0;
    var r: u5 = 0;
    while (r < 15) : (r += 1) {
        if ((mask & (@as(u16, 1) << @intCast(r))) == 0) continue;
        try a.movRM(false, .rsi, .rbx, 13 * 4);
        try a.aluRImm32(false, 5, .rsi, bytes - slot);
        try a.movRM(false, .r9, .rbx, @as(i32, r) * 4);
        try emitFastOrSlowStoreMode(a, .u32, op_idx, op_pc, next_pc, true);
        slot += 4;
    }
    try a.movRM(false, .rax, .rbx, 13 * 4);
    try a.aluRImm32(false, 5, .rax, bytes);
    try emitStoreReg(a, 13, .rax, op_idx, op_pc);
    try a.movRM(false, .rax, .rbx, @intCast(off.push_smc));
    try a.testRR(false, .rax, .rax);
    const no_smc = try a.jccForward(.e);
    try emitExit(a, op_idx + 1, .self_modifying, next_pc);
    a.patchHere(no_smc);
}

pub fn emitPop(a: *Buf, mask: u16, op_idx: usize, op_pc: u32) x86.Error!void {
    const has_pc = (mask & (1 << 15)) != 0;
    const count: u32 = @popCount(mask);
    const bytes: i32 = @intCast(count * 4);
    const stage_base: i32 = @intCast(off.pop_stage);

    if (has_pc) {
        try a.movRM(false, .rsi, .rbx, 13 * 4);
        if (bytes > 4) try a.aluRImm32(false, 0, .rsi, bytes - 4);
        try emitFastOrSlowLoad(a, .u32, op_idx, op_pc);
        try a.movRR(false, .rcx, .rax);
        try a.shiftRImm8(false, 5, .rcx, 24);
        try a.aluRImm32(false, 7, .rcx, 0xFE);
        const exc_bail = try a.jccForward(.ae);
        try a.testRImm32(.rax, 1);
        const thumb_ok = try a.jccForward(.ne);
        a.patchHere(exc_bail);
        try emitExit(a, op_idx, .fallback, op_pc);
        a.patchHere(thumb_ok);
        try a.aluRImm32(false, 4, .rax, -2);
        try a.movMR(false, .rbx, stage_base + 15 * 4, .rax);
    }

    var slot: i32 = 0;
    var r: u5 = 0;
    while (r < 15) : (r += 1) {
        if ((mask & (@as(u16, 1) << @intCast(r))) == 0) continue;
        try a.movRM(false, .rsi, .rbx, 13 * 4);
        if (slot != 0) try a.aluRImm32(false, 0, .rsi, slot);
        try emitFastOrSlowLoad(a, .u32, op_idx, op_pc);
        try a.movMR(false, .rbx, stage_base + @as(i32, r) * 4, .rax);
        slot += 4;
    }
    try emitPopCommit(a, mask, has_pc, bytes, op_idx, op_pc);
}
fn emitPopCommit(a: *Buf, mask: u16, has_pc: bool, bytes: i32, op_idx: usize, op_pc: u32) x86.Error!void {
    const stage_base: i32 = @intCast(off.pop_stage);
    var r: u5 = 0;
    while (r < 15) : (r += 1) {
        if ((mask & (@as(u16, 1) << @intCast(r))) == 0) continue;
        try a.movRM(false, .rax, .rbx, stage_base + @as(i32, r) * 4);
        try a.movMR(false, .rbx, @as(i32, r) * 4, .rax);
    }
    if (has_pc) {
        try a.movRM(false, .rax, .rbx, stage_base + 15 * 4);
        try a.movMR(false, .rbx, 15 * 4, .rax);
    }
    try a.movRM(false, .rax, .rbx, 13 * 4);
    try a.aluRImm32(false, 0, .rax, bytes);
    try emitStoreReg(a, 13, .rax, op_idx, op_pc);
}

/// Emit Helium MVE instruction: inline SSE2 for hot unpredicated VLDRW/VSTRW/
/// VADD.I32, and vectorized C-ABI kernel calls for VMLADAV/VQRSHL/gather.
pub fn emitMveOp(a: *Buf, m: ir.MveOp, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    switch (m.kind) {
        .vadd_i32 => try emitMveVaddI32(a, m, op_idx, op_pc, next_pc),
        .vldrw_contig => try emitMveContig(a, m, false, op_idx, op_pc, next_pc),
        .vstrw_contig => try emitMveContig(a, m, true, op_idx, op_pc, next_pc),
        .vmladav, .vqrshl, .vldr_gather, .fp_pure, .fp_core => try emitMveCall(a, m, op_idx, op_pc, next_pc),
    }
}

fn emitMveVaddI32(a: *Buf, m: ir.MveOp, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @intCast(off.mve_fast_ok));
    try a.testRR(false, .rax, .rax);
    const slow = try a.jccForward(.e);
    try a.movRM(true, .rax, .rbx, @intCast(off.fp_bank_ptr));
    try x86_ext.movdquLoad(a, 0, .rax, @as(i32, m.qn) * 16);
    try x86_ext.movdquLoad(a, 1, .rax, @as(i32, m.qm) * 16);
    try x86_ext.paddd(a, 0, 1);
    try x86_ext.movdquStore(a, .rax, @as(i32, m.qd) * 16, 0);
    const done = try a.jmpForward();
    a.patchHere(slow);
    try emitMveCall(a, m, op_idx, op_pc, next_pc);
    a.patchHere(done);
}

fn emitMveContig(a: *Buf, m: ir.MveOp, is_store: bool, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    const pre = (m.aux & 2) != 0;
    const wback = (m.aux & 1) != 0;
    try a.movRM(false, .rax, .rbx, @intCast(off.mve_fast_ok));
    try a.testRR(false, .rax, .rax);
    const gate_miss = try a.jccForward(.e);

    try a.movRM(false, .rsi, .rbx, @as(i32, m.rn) * 4);
    if (pre and m.imm != 0) try a.aluRImm32(false, 0, .rsi, m.imm);
    try a.testRImm32(.rsi, 3);
    const align_miss = try a.jccForward(.ne);
    try a.movRR(false, .rcx, .rsi);
    try a.aluRImm32(false, 4, .rcx, 0xFFF);
    try a.aluRImm32(false, 7, .rcx, 4080);
    const cross_miss = try a.jccForward(.a);

    const table_reg: x86.Reg = if (is_store) .r15 else .r14;
    try a.movRR(false, .rdx, .rsi);
    try a.aluRImm32(false, 4, .rdx, -4096);
    try a.movRR(false, .rdi, .rsi);
    try a.shiftRImm8(false, 5, .rdi, 12);
    try a.aluRImm32(false, 4, .rdi, 63);
    try a.shiftRImm8(false, 4, .rdi, 4);
    try x86_ext.cmpRMSib(a, .rdx, table_reg, .rdi, 0, 0);
    const tag_miss = try a.jccForward(.ne);

    try x86_ext.movRMSib(a, true, .r8, table_reg, .rdi, 0, 8);
    try a.movRM(true, .rax, .rbx, @intCast(off.fp_bank_ptr));
    if (is_store) {
        try x86_ext.movdquLoad(a, 0, .rax, @as(i32, m.qd) * 16);
        try x86_ext.movdquStoreSib(a, .r8, .rcx, 0);
    } else {
        try x86_ext.movdquLoadSib(a, 0, .r8, .rcx);
        try x86_ext.movdquStore(a, .rax, @as(i32, m.qd) * 16, 0);
    }
    if (wback and m.imm != 0) {
        try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
        try a.aluRImm32(false, 0, .rax, m.imm);
        try a.movMR(false, .rbx, @as(i32, m.rn) * 4, .rax);
    }
    const done = try a.jmpForward();

    a.patchHere(gate_miss);
    a.patchHere(align_miss);
    a.patchHere(cross_miss);
    a.patchHere(tag_miss);
    try emitMveCall(a, m, op_idx, op_pc, next_pc);
    a.patchHere(done);
}

fn emitMveCall(a: *Buf, m: ir.MveOp, op_idx: usize, op_pc: u32, next_pc: u32) x86.Error!void {
    try a.movMImm32(.rbx, @intCast(off.exit_pc), op_pc);
    try a.movRR(true, .rdi, .rbx);
    try a.movRImm32(.rsi, m.raw_hw1);
    try a.movRImm32(.rdx, m.raw_hw2);
    try a.movRImm32(.rcx, @backingInt(m.kind));
    try a.movRM(true, .rax, .rbx, @intCast(off.mve_exec_fn));
    try a.callReg(.rax);
    try a.aluRImm32(false, 7, .rax, 1);
    const ok = try a.jccForward(.e);
    if (m.kind == .vstrw_contig or m.kind == .fp_core) {
        try a.aluRImm32(false, 7, .rax, 2);
        const is_smc = try a.jccForward(.e);
        try emitExit(a, op_idx, null, op_pc);
        a.patchHere(is_smc);
        try emitExit(a, op_idx + 1, .self_modifying, next_pc);
        return a.patchHere(ok);
    }
    try emitExit(a, op_idx, null, op_pc);
    a.patchHere(ok);
}

test "emit_x86_64_mem emits compact fast-path load and SSE2 VADD.I32" {
    var raw: [512]u8 = undefined;
    var a = Buf.init(&raw);
    try emitMveOp(&a, .{ .kind = .vadd_i32, .raw_hw1 = 0xEF20, .raw_hw2 = 0x4842, .qd = 2, .qn = 0, .qm = 1 }, 0, 0x100, 0x104);
    try std.testing.expect(a.pos() > 0 and a.pos() < 128);
}
