//! Native AArch64 (ARM64) machine-code emitter backend for Armv8.1-M IR
//! (RA8EMU-1429).
//!
//! Compiles and unit-tests cleanly on x86_64 hosts; runs natively on ARM64
//! Linux/macOS. Uses AAPCS64 callee-saved registers:
//!   x19 = ctx (*RuntimeContext), w20 = xpsr, x21 = budget_left,
//!   x22 = fast_read_ptr, x23 = fast_write_ptr, x24 = dispatch_ptr.
const std = @import("std");

const a64 = @import("a64_asm.zig");
const ir = @import("ir.zig");
const trampoline = @import("trampoline.zig");

const Buf = a64.Buf;
const off = trampoline.offsets;

const r_ctx: u5 = 19;
const r_xpsr: u5 = 20;
const r_budget: u5 = 21;
const r_fread: u5 = 22;
const r_fwrite: u5 = 23;
const r_disp: u5 = 24;
const r_sp: u5 = 31;
const r_zr: u5 = 31;

/// Emit AAPCS64 trampoline entry: `fn(ctx: *RuntimeContext, entry: usize) callconv(.c) void`.
pub fn emitTrampolineEntry(a: *Buf) a64.Error!void {
    try a.stp64(29, 30, r_sp, -8, true); // sp -= 64
    try a.stp64(19, 20, r_sp, 2, false);
    try a.stp64(21, 22, r_sp, 4, false);
    try a.stp64(23, 24, r_sp, 6, false);

    try a.movReg(true, r_ctx, 0);
    try a.ldrUoff(false, r_xpsr, r_ctx, off.xpsr);
    try a.ldrUoff(true, r_budget, r_ctx, off.budget_left);
    try a.ldrUoff(true, r_fread, r_ctx, off.fast_read_ptr);
    try a.ldrUoff(true, r_fwrite, r_ctx, off.fast_write_ptr);
    try a.ldrUoff(true, r_disp, r_ctx, off.dispatch_ptr);
    try a.br(1); // jump to entry_code in x1
}

/// Emit AAPCS64 trampoline exit stub restoring callee-saved registers.
pub fn emitExitStub(a: *Buf) a64.Error!void {
    try a.strUoff(false, r_xpsr, r_ctx, off.xpsr);
    try a.strUoff(true, r_budget, r_ctx, off.budget_left);
    try a.ldp64(23, 24, r_sp, 6, false);
    try a.ldp64(21, 22, r_sp, 4, false);
    try a.ldp64(19, 20, r_sp, 2, false);
    try a.ldp64(29, 30, r_sp, 8, true); // sp += 64
    try a.ret();
}

/// Compile one `BlockIr` into native AArch64 machine code.
pub fn emitBlock(a: *Buf, blk: *const ir.BlockIr) a64.Error!void {
    const entry_pos = a.pos();
    const exec_count = blk.executableCount();

    if (exec_count == 0) {
        const r: trampoline.ExitReason = if (blk.len > 0 and blk.ops[0].kind == .breakpoint) .breakpoint else .fallback;
        return emitExit(a, 0, r, blk.start_pc);
    }

    // Cycle-budget guard: cmp x21, #exec_count; b.hs budget_ok
    try a.addSubImm(true, true, true, r_zr, r_budget, @intCast(exec_count));
    const budget_ok = try a.bCondForward(0x2); // CS/HS
    try emitExit(a, 0, .budget_low, blk.start_pc);
    a.patchHere(budget_ok);

    var terminated = false;
    for (blk.items(), 0..) |op, i| {
        if (try emitOp(a, blk, op, i, entry_pos, exec_count)) {
            terminated = true;
            break;
        }
    }
    if (!terminated) {
        try emitChainToConst(a, blk.end_pc, null, exec_count);
    }
}

fn emitOp(
    a: *Buf,
    blk: *const ir.BlockIr,
    op: ir.Op,
    op_idx: usize,
    entry_pos: usize,
    exec_count: usize,
) a64.Error!bool {
    switch (op.kind) {
        .nop => return false,
        .mov_imm => |m| try emitMov(a, m.rd, null, m.imm, m.flags, op_idx, op.pc),
        .mov_reg => |m| try emitMov(a, m.rd, m.rm, 0, m.flags, op_idx, op.pc),
        .movt => |m| {
            try a.ldrUoff(false, 0, r_ctx, @as(u32, m.rd) * 4);
            try a.movk(false, 0, m.imm16, 1);
            try a.strUoff(false, 0, r_ctx, @as(u32, m.rd) * 4);
        },
        .alu_imm => |m| try emitAluImm(a, m, op_idx, op.pc),
        .alu_reg => |m| try emitAluReg(a, m, op_idx, op.pc),
        .shift_imm => |m| try emitShiftImm(a, m, op_idx, op.pc),
        .cmp_imm => |m| try emitCmp(a, m.rn, null, m.imm, m.negate),
        .cmp_reg => |m| try emitCmp(a, m.rn, m.rm, 0, m.negate),
        .tst_reg => |m| try emitTstReg(a, m),
        .extend => |m| try emitExtend(a, m),
        .load_imm => |m| try emitLoadImm(a, m, op_idx, op.pc),
        .store_imm => |m| try emitStoreImm(a, m, op_idx, op.pc, op.nextPc()),
        .branch => |b| {
            if (b.link) {
                try a.movImm32(0, op.nextPc() | 1);
                try a.strUoff(false, 0, r_ctx, 14 * 4);
            }
            const loop: ?usize = if (b.target == blk.start_pc) entry_pos else null;
            try emitChainToConst(a, b.target, loop, exec_count);
            return true;
        },
        .branch_cond => |b| {
            try a.msrNzcv(r_xpsr);
            const taken = try a.bCondForward(@backingInt(b.cond));
            try emitChainToConst(a, b.fallthrough, if (b.fallthrough == blk.start_pc) entry_pos else null, exec_count);
            a.patchHere(taken);
            try emitChainToConst(a, b.target, if (b.target == blk.start_pc) entry_pos else null, exec_count);
            return true;
        },
        .cbz => |c| {
            try a.ldrUoff(false, 0, r_ctx, @as(u32, c.rn) * 4);
            const taken = try a.cbzForward(false, c.non_zero, 0);
            try emitChainToConst(a, c.fallthrough, if (c.fallthrough == blk.start_pc) entry_pos else null, exec_count);
            a.patchHere(taken);
            try emitChainToConst(a, c.target, if (c.target == blk.start_pc) entry_pos else null, exec_count);
            return true;
        },
        .breakpoint => {
            try emitExit(a, op_idx, .breakpoint, op.pc);
            return true;
        },
        else => {
            try emitExit(a, op_idx, .fallback, op.pc);
            return true;
        },
    }
    return false;
}

fn emitMov(a: *Buf, rd: u4, rm: ?u4, imm: u32, flags: ir.FlagMode, op_idx: usize, op_pc: u32) a64.Error!void {
    if (rm) |src| try a.ldrUoff(false, 0, r_ctx, @as(u32, src) * 4) else try a.movImm32(0, imm);
    if (flags != .none) {
        try a.logicReg(false, 3, false, r_zr, 0, 0);
        try emitCaptureNz(a);
    }
    try emitStoreGuestReg(a, rd, 0, op_idx, op_pc);
}

fn emitAluImm(a: *Buf, m: ir.AluImm, op_idx: usize, op_pc: u32) a64.Error!void {
    try a.ldrUoff(false, 0, r_ctx, @as(u32, m.rn) * 4);
    try a.movImm32(1, m.imm);
    const set_f = m.flags != .none;
    switch (m.op) {
        .add => try a.addSubReg(false, false, set_f, 0, 0, 1),
        .sub => try a.addSubReg(false, true, set_f, 0, 0, 1),
        .rsb => try a.addSubReg(false, true, set_f, 0, 1, 0),
        .and_ => try a.logicReg(false, if (set_f) 3 else 0, false, 0, 0, 1),
        .bic => try a.logicReg(false, if (set_f) 3 else 0, true, 0, 0, 1),
        .orr => {
            try a.logicReg(false, 1, false, 0, 0, 1);
            if (set_f) try a.logicReg(false, 3, false, r_zr, 0, 0);
        },
        .eor => {
            try a.logicReg(false, 2, false, 0, 0, 1);
            if (set_f) try a.logicReg(false, 3, false, r_zr, 0, 0);
        },
        else => {},
    }
    try emitCaptureFlags(a, m.flags);
    try emitStoreGuestReg(a, m.rd, 0, op_idx, op_pc);
}

fn emitAluReg(a: *Buf, m: ir.AluReg, op_idx: usize, op_pc: u32) a64.Error!void {
    try a.ldrUoff(false, 0, r_ctx, @as(u32, m.rn) * 4);
    try a.ldrUoff(false, 1, r_ctx, @as(u32, m.rm) * 4);
    try emitShiftReg(a, 1, 2, m.shift_op, m.shift_imm);
    const set_f = m.flags != .none;
    switch (m.op) {
        .add => try a.addSubReg(false, false, set_f, 0, 0, 1),
        .sub => try a.addSubReg(false, true, set_f, 0, 0, 1),
        .adc => {
            try a.msrNzcv(r_xpsr);
            try a.adcSbcReg(false, false, set_f, 0, 0, 1);
        },
        .sbc => {
            try a.msrNzcv(r_xpsr);
            try a.adcSbcReg(false, true, set_f, 0, 0, 1);
        },
        .rsb => try a.addSubReg(false, true, set_f, 0, 1, 0),
        .and_ => try a.logicReg(false, if (set_f) 3 else 0, false, 0, 0, 1),
        .bic => try a.logicReg(false, if (set_f) 3 else 0, true, 0, 0, 1),
        .orr => {
            try a.logicReg(false, 1, false, 0, 0, 1);
            if (set_f) try a.logicReg(false, 3, false, r_zr, 0, 0);
        },
        .orn => {
            try a.logicReg(false, 1, true, 0, 0, 1);
            if (set_f) try a.logicReg(false, 3, false, r_zr, 0, 0);
        },
        .eor => {
            try a.logicReg(false, 2, false, 0, 0, 1);
            if (set_f) try a.logicReg(false, 3, false, r_zr, 0, 0);
        },
        .mvn => {
            try a.logicReg(false, 1, true, 0, r_zr, 1);
            if (set_f) try a.logicReg(false, 3, false, r_zr, 0, 0);
        },
        .mul => {
            try a.mul32(0, 0, 1);
            if (set_f) try a.logicReg(false, 3, false, r_zr, 0, 0);
        },
    }
    try emitCaptureFlags(a, m.flags);
    try emitStoreGuestReg(a, m.rd, 0, op_idx, op_pc);
}

fn emitShiftReg(a: *Buf, reg: u5, tmp: u5, op: ir.ShiftOp, amt: u5) a64.Error!void {
    if (amt == 0) return;
    switch (op) {
        .lsl => try a.ubfm32(reg, reg, @intCast((32 - @as(u6, amt)) & 31), @intCast(31 - amt)),
        .lsr => try a.ubfm32(reg, reg, amt, 31),
        .asr => try a.sbfm32(reg, reg, amt, 31),
        .ror => {
            try a.movImm32(tmp, amt);
            try a.shiftReg32(3, reg, reg, tmp);
        },
    }
}

fn emitShiftImm(a: *Buf, m: ir.ShiftImm, op_idx: usize, op_pc: u32) a64.Error!void {
    try a.ldrUoff(false, 0, r_ctx, @as(u32, m.rm) * 4);
    if (m.amount == 0 or m.amount == 32) return emitExit(a, op_idx, .fallback, op_pc);
    const amt: u5 = @intCast(m.amount);
    if (m.flags == .nzc) {
        const bit_idx: u6 = if (m.op == .lsl) 32 - @as(u6, amt) else @as(u6, amt) - 1;
        try a.ubfm32(2, 0, bit_idx, bit_idx); // w2 = carry bit
    }
    try emitShiftReg(a, 0, 1, m.op, amt);
    if (m.flags != .none) {
        try a.logicReg(false, 3, false, r_zr, 0, 0);
        try emitCaptureNz(a);
        if (m.flags == .nzc) try a.bfi32(r_xpsr, 2, 29, 1);
    }
    try emitStoreGuestReg(a, m.rd, 0, op_idx, op_pc);
}

fn emitCmp(a: *Buf, rn: u4, rm: ?u4, imm: u32, negate: bool) a64.Error!void {
    try a.ldrUoff(false, 0, r_ctx, @as(u32, rn) * 4);
    if (rm) |r| try a.ldrUoff(false, 1, r_ctx, @as(u32, r) * 4) else try a.movImm32(1, imm);
    try a.addSubReg(false, !negate, true, r_zr, 0, 1);
    try emitCaptureNzcv(a);
}

fn emitTstReg(a: *Buf, m: ir.TstReg) a64.Error!void {
    try a.ldrUoff(false, 0, r_ctx, @as(u32, m.rn) * 4);
    try a.ldrUoff(false, 1, r_ctx, @as(u32, m.rm) * 4);
    try a.logicReg(false, 3, false, r_zr, 0, 1);
    try emitCaptureNz(a);
}

fn emitExtend(a: *Buf, m: ir.Extend) a64.Error!void {
    try a.ldrUoff(false, 0, r_ctx, @as(u32, m.rm) * 4);
    switch (m.op) {
        .sxtb => try a.sbfm32(0, 0, 0, 7),
        .sxth => try a.sbfm32(0, 0, 0, 15),
        .uxtb => try a.ubfm32(0, 0, 0, 7),
        .uxth => try a.ubfm32(0, 0, 0, 15),
        .rev => try a.rev32(0, 0, false),
        .rev16 => try a.rev32(0, 0, true),
        .clz => {},
    }
    try a.strUoff(false, 0, r_ctx, @as(u32, m.rd) * 4);
}

fn emitLoadImm(a: *Buf, m: ir.MemImm, op_idx: usize, op_pc: u32) a64.Error!void {
    if (m.writeback) return emitExit(a, op_idx, .fallback, op_pc);
    if (m.abs_addr) |abs| {
        try a.movImm32(1, abs);
    } else {
        try a.ldrUoff(false, 1, r_ctx, @as(u32, m.rn) * 4);
        if (m.offset != 0) {
            try a.movImm32(2, @bitCast(m.offset));
            try a.addSubReg(false, false, false, 1, 1, 2);
        }
    }
    try a.movReg(true, 0, r_ctx);
    try a.movImm32(2, @backingInt(m.width));
    try a.ldrUoff(true, 3, r_ctx, off.mem_read_fn);
    try a.blr(3);
    const ok = try a.cbzForward(false, true, 0);
    try emitExit(a, op_idx, null, op_pc);
    a.patchHere(ok);
    // Unpack value from high 32 bits of x0: `ubfm x0, x0, #32, #63` = LSR x0, x0, #32
    try a.emit(0xD360_FC00);
    try emitStoreGuestReg(a, m.rt, 0, op_idx, op_pc);
}

fn emitStoreImm(a: *Buf, m: ir.MemImm, op_idx: usize, op_pc: u32, next_pc: u32) a64.Error!void {
    if (m.writeback) return emitExit(a, op_idx, .fallback, op_pc);
    try a.ldrUoff(false, 1, r_ctx, @as(u32, m.rn) * 4);
    if (m.offset != 0) {
        try a.movImm32(2, @bitCast(m.offset));
        try a.addSubReg(false, false, false, 1, 1, 2);
    }
    try a.movReg(true, 0, r_ctx);
    try a.movImm32(2, @backingInt(m.width));
    try a.ldrUoff(false, 3, r_ctx, @as(u32, m.rt) * 4);
    try a.ldrUoff(true, 4, r_ctx, off.mem_write_fn);
    try a.blr(4);
    try a.addSubImm(false, true, true, r_zr, 0, 1);
    const ok = try a.bCondForward(0x0); // EQ
    try a.addSubImm(false, true, true, r_zr, 0, 2);
    const smc = try a.bCondForward(0x0);
    try emitExit(a, op_idx, null, op_pc);
    a.patchHere(smc);
    try emitExit(a, op_idx + 1, .self_modifying, next_pc);
    a.patchHere(ok);
}

fn emitStoreGuestReg(a: *Buf, rd: u4, reg: u5, op_idx: usize, op_pc: u32) a64.Error!void {
    if (rd == 13) {
        // Align SP[1:0] = 0 and check SP limit.
        try a.movImm32(2, 0xFFFF_FFFC);
        try a.logicReg(false, 0, false, reg, reg, 2);
        try a.ldrUoff(false, 2, r_ctx, off.sp_check_enabled);
        const skip_lim = try a.cbzForward(false, false, 2);
        try a.ldrUoff(false, 2, r_ctx, off.sp_limit);
        try a.addSubReg(false, true, true, r_zr, reg, 2);
        const lim_ok = try a.bCondForward(0x2); // HS
        try emitExit(a, op_idx, .fault, op_pc);
        a.patchHere(lim_ok);
        a.patchHere(skip_lim);
    }
    try a.strUoff(false, reg, r_ctx, @as(u32, rd) * 4);
}

fn emitCaptureFlags(a: *Buf, mode: ir.FlagMode) a64.Error!void {
    if (mode == .nzcv) try emitCaptureNzcv(a) else if (mode != .none) try emitCaptureNz(a);
}

fn emitCaptureNz(a: *Buf) a64.Error!void {
    try a.mrsNzcv(1);
    try a.ubfm32(1, 1, 30, 31); // extract N, Z into bits [1:0]
    try a.bfi32(r_xpsr, 1, 30, 2);
}

fn emitCaptureNzcv(a: *Buf) a64.Error!void {
    try a.mrsNzcv(1);
    try a.ubfm32(1, 1, 28, 31); // extract N, Z, C, V into bits [3:0]
    try a.bfi32(r_xpsr, 1, 28, 4);
}

fn emitChainToConst(a: *Buf, target_pc: u32, self_loop_pos: ?usize, exec_count: usize) a64.Error!void {
    try a.addSubImm(true, true, false, r_budget, r_budget, @intCast(exec_count));
    if (self_loop_pos) |loop_pos| {
        try a.bRel(loop_pos);
        return;
    }
    try a.movImm32(0, target_pc);
    // idx = ((w0 >> 1) ^ (w0 >> 11)) & (dispatch_count - 1); x1 = idx * 16
    try a.ubfm32(1, 0, 1, 31);
    try a.ubfm32(2, 0, 11, 31);
    try a.logicReg(false, 2, false, 1, 1, 2);
    try a.movImm32(2, @intCast(trampoline.dispatch_count - 1));
    try a.logicReg(false, 0, false, 1, 1, 2);
    try a.ubfm32(1, 1, 28, 27); // lsl w1, w1, #4
    try a.addSubReg(true, false, false, 2, r_disp, 1);
    try a.ldrUoff(false, 3, 2, 0);
    try a.addSubReg(false, true, true, r_zr, 3, 0);
    const miss = try a.bCondForward(0x1); // NE
    try a.ldrUoff(true, 3, 2, 8);
    try a.br(3);

    a.patchHere(miss);
    try a.movImm32(3, @backingInt(trampoline.ExitReason.block_miss));
    try a.strUoff(false, 3, r_ctx, off.exit_reason);
    try a.strUoff(false, 0, r_ctx, off.exit_pc);
    try a.strUoff(false, 0, r_ctx, 15 * 4);
    try a.ldrUoff(true, 3, r_ctx, off.exit_stub_ptr);
    try a.br(3);
}

fn emitExit(a: *Buf, retired: usize, reason: ?trampoline.ExitReason, exit_pc: u32) a64.Error!void {
    if (retired > 0) {
        try a.addSubImm(true, true, false, r_budget, r_budget, @intCast(retired));
    }
    if (reason) |r| {
        try a.movImm32(0, @backingInt(r));
        try a.strUoff(false, 0, r_ctx, off.exit_reason);
    }
    try a.movImm32(0, exit_pc);
    try a.strUoff(false, 0, r_ctx, off.exit_pc);
    try a.strUoff(false, 0, r_ctx, 15 * 4);
    try a.ldrUoff(true, 0, r_ctx, off.exit_stub_ptr);
    try a.br(0);
}

test "emit_aarch64 emits valid 4-byte aligned trampoline and ALU loop on x86_64 host" {
    var raw: [1024]u8 = undefined;
    var a = Buf.init(&raw);
    try emitTrampolineEntry(&a);
    const exit_off = a.pos();
    try emitExitStub(&a);
    const blk_off = a.pos();

    var blk: ir.BlockIr = .{ .start_pc = 0x100, .end_pc = 0x100 };
    _ = blk.push(.{ .pc = 0x100, .size = 2, .kind = .{ .alu_imm = .{
        .op = .sub,
        .rd = 3,
        .rn = 3,
        .imm = 1,
        .flags = .nzcv,
    } } });
    _ = blk.push(.{ .pc = 0x102, .size = 2, .kind = .{ .branch_cond = .{
        .cond = .ne,
        .target = 0x100,
        .fallthrough = 0x104,
    } } });
    try emitBlock(&a, &blk);

    try std.testing.expectEqual(@as(usize, 0), a.pos() & 3);
    try std.testing.expect(exit_off > 0 and blk_off > exit_off and a.pos() > blk_off);
    // Verify trampoline entry begins with `stp x29, x30, [sp, #-64]!` and exit ends with `ret`.
    try std.testing.expectEqual(@as(u32, 0xA9BC_7BFD), std.mem.readInt(u32, raw[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xD65F_03C0), std.mem.readInt(u32, raw[blk_off - 4 ..][0..4], .little));
}
