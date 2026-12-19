//! Native x86_64 trampoline, branch, and block-chaining backend (RA8EMU-1428).
const std = @import("std");

const alu_emit = @import("emit_x86_64_alu.zig");
const ir = @import("ir.zig");
const mem_emit = @import("emit_x86_64_mem.zig");
const trampoline = @import("trampoline.zig");
const x86 = @import("x86_asm.zig");
const x86_ext = @import("x86_asm_ext.zig");

const Buf = x86.Buf;
const off = trampoline.offsets;

/// Emit shared SysV AMD64 trampoline entry: `fn(ctx: *RuntimeContext, code: usize) callconv(.c) void`.
pub fn emitTrampolineEntry(a: *Buf) x86.Error!void {
    try a.pushReg(.rbx);
    try a.pushReg(.rbp);
    try a.pushReg(.r12);
    try a.pushReg(.r13);
    try a.pushReg(.r14);
    try a.pushReg(.r15);
    try a.aluRImm32(true, 5, .rsp, 8);

    try a.movRR(true, .rbx, .rdi);
    try a.movRM(false, .r12, .rbx, @intCast(off.xpsr));
    try a.movRM(true, .r13, .rbx, @intCast(off.budget_left));
    try a.movRM(true, .r14, .rbx, @intCast(off.fast_read_ptr));
    try a.movRM(true, .r15, .rbx, @intCast(off.fast_write_ptr));
    try a.movRM(true, .rbp, .rbx, @intCast(off.dispatch_ptr));
    try a.jmpReg(.rsi);
}

/// Emit shared trampoline exit stub restoring SysV AMD64 callee-saved state.
pub fn emitExitStub(a: *Buf) x86.Error!void {
    try a.movMR(false, .rbx, @intCast(off.xpsr), .r12);
    try a.movMR(true, .rbx, @intCast(off.budget_left), .r13);
    try a.aluRImm32(true, 0, .rsp, 8);
    try a.popReg(.r15);
    try a.popReg(.r14);
    try a.popReg(.r13);
    try a.popReg(.r12);
    try a.popReg(.rbp);
    try a.popReg(.rbx);
    try a.ret();
}

/// Compile one `BlockIr` into native x86_64 machine code in `a`.
pub fn emitBlock(a: *Buf, blk: *const ir.BlockIr) x86.Error!void {
    const entry_pos = a.pos();
    const exec_count = blk.executableCount();

    if (exec_count == 0) {
        const reason: trampoline.ExitReason = if (blk.len > 0 and blk.ops[0].kind == .breakpoint)
            .breakpoint
        else
            .fallback;
        try mem_emit.emitExit(a, 0, reason, blk.start_pc);
        return;
    }

    try a.aluRImm32(true, 7, .r13, @intCast(exec_count));
    const budget_ok = try a.jccForward(.ae);
    try mem_emit.emitExit(a, 0, .budget_low, blk.start_pc);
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
) x86.Error!bool {
    switch (op.kind) {
        .nop => return false,
        .mov_imm => |m| try alu_emit.emitMovImm(a, m, op_idx, op.pc),
        .mov_reg => |m| try alu_emit.emitMovReg(a, m, op_idx, op.pc),
        .movt => |m| try alu_emit.emitMovt(a, m),
        .alu_imm => |m| try alu_emit.emitAluImm(a, m, op_idx, op.pc),
        .alu_reg => |m| try alu_emit.emitAluReg(a, m, op_idx, op.pc),
        .shift_imm => |m| try alu_emit.emitShiftImm(a, m, op_idx, op.pc),
        .shift_reg => |m| try alu_emit.emitShiftReg(a, m, op_idx, op.pc),
        .cmp_imm => |m| try alu_emit.emitCmpImm(a, m),
        .cmp_reg => |m| try alu_emit.emitCmpReg(a, m),
        .tst_reg => |m| try alu_emit.emitTstReg(a, m),
        .tst_imm => |m| try alu_emit.emitTstImm(a, m),
        .extend => |m| try alu_emit.emitExtend(a, m),
        .load_imm => |m| try mem_emit.emitLoadImm(a, m, op_idx, op.pc),
        .load_reg => |m| try mem_emit.emitLoadReg(a, m, op_idx, op.pc),
        .store_imm => |m| try mem_emit.emitStoreImm(a, m, op_idx, op.pc, op.nextPc()),
        .store_reg => |m| try mem_emit.emitStoreRegOp(a, m, op_idx, op.pc, op.nextPc()),
        .push => |m| try mem_emit.emitPush(a, m.reg_mask, op_idx, op.pc, op.nextPc()),
        .pop => |m| {
            try mem_emit.emitPop(a, m.reg_mask, op_idx, op.pc);
            if ((m.reg_mask & (1 << 15)) != 0) {
                try a.movRM(false, .rax, .rbx, 15 * 4);
                try emitChainToReg(a, exec_count);
                return true;
            }
        },
        .mve_op => |m| try mem_emit.emitMveOp(a, m, op_idx, op.pc),
        .branch => |b| {
            if (b.link) try a.movMImm32(.rbx, 14 * 4, op.nextPc() | 1);
            const loop: ?usize = if (b.target == blk.start_pc) entry_pos else null;
            try emitChainToConst(a, b.target, loop, exec_count);
            return true;
        },
        .branch_cond => |b| {
            try emitBranchCond(a, blk.start_pc, b, entry_pos, exec_count);
            return true;
        },
        .cbz => |c| {
            try emitCbz(a, blk.start_pc, c, entry_pos, exec_count);
            return true;
        },
        .bx => |b| {
            try emitBx(a, b, op_idx, op.pc, op.nextPc(), exec_count);
            return true;
        },
        .breakpoint => {
            try mem_emit.emitExit(a, op_idx, .breakpoint, op.pc);
            return true;
        },
        .fallback => {
            try mem_emit.emitExit(a, op_idx, .fallback, op.pc);
            return true;
        },
    }
    return false;
}

fn emitBranchCond(a: *Buf, start_pc: u32, b: ir.BranchCond, entry_pos: usize, exec_count: usize) x86.Error!void {
    const taken = try emitCondJump(a, b.cond);
    try emitChainToConst(a, b.fallthrough, if (b.fallthrough == start_pc) entry_pos else null, exec_count);
    a.patchHere(taken);
    try emitChainToConst(a, b.target, if (b.target == start_pc) entry_pos else null, exec_count);
}

fn emitCondJump(a: *Buf, cond: ir.Cond) x86.Error!x86.Patch {
    return switch (cond) {
        .eq => blk: {
            try a.btRImm8(.r12, 30);
            break :blk try a.jccForward(.b);
        },
        .ne => blk: {
            try a.btRImm8(.r12, 30);
            break :blk try a.jccForward(.ae);
        },
        .cs => blk: {
            try a.btRImm8(.r12, 29);
            break :blk try a.jccForward(.b);
        },
        .cc => blk: {
            try a.btRImm8(.r12, 29);
            break :blk try a.jccForward(.ae);
        },
        .mi => blk: {
            try a.btRImm8(.r12, 31);
            break :blk try a.jccForward(.b);
        },
        .pl => blk: {
            try a.btRImm8(.r12, 31);
            break :blk try a.jccForward(.ae);
        },
        .vs => blk: {
            try a.btRImm8(.r12, 28);
            break :blk try a.jccForward(.b);
        },
        .vc => blk: {
            try a.btRImm8(.r12, 28);
            break :blk try a.jccForward(.ae);
        },
        .hi, .ls => blk: {
            try a.movRR(false, .rax, .r12);
            try a.aluRImm32(false, 4, .rax, 0x6000_0000);
            try a.aluRImm32(false, 7, .rax, 0x2000_0000);
            break :blk try a.jccForward(if (cond == .hi) .e else .ne);
        },
        .ge, .lt => blk: {
            try a.movRR(false, .rax, .r12);
            try a.shiftRImm8(false, 5, .rax, 3);
            try a.aluRR(false, 0x31, .rax, .r12);
            try a.testRImm32(.rax, 0x1000_0000);
            break :blk try a.jccForward(if (cond == .ge) .e else .ne);
        },
        .gt, .le => blk: {
            try a.movRR(false, .rax, .r12);
            try a.shiftRImm8(false, 5, .rax, 3);
            try a.aluRR(false, 0x31, .rax, .r12);
            try a.aluRImm32(false, 4, .rax, 0x1000_0000);
            try a.movRR(false, .rcx, .r12);
            try a.aluRImm32(false, 4, .rcx, 0x4000_0000);
            try a.aluRR(false, 0x09, .rax, .rcx);
            break :blk try a.jccForward(if (cond == .gt) .e else .ne);
        },
        .al, .nv => try a.jmpForward(),
    };
}

fn emitCbz(a: *Buf, start_pc: u32, c: ir.Cbz, entry_pos: usize, exec_count: usize) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, c.rn) * 4);
    try a.testRR(false, .rax, .rax);
    const taken = try a.jccForward(if (c.non_zero) .ne else .e);
    try emitChainToConst(a, c.fallthrough, if (c.fallthrough == start_pc) entry_pos else null, exec_count);
    a.patchHere(taken);
    try emitChainToConst(a, c.target, if (c.target == start_pc) entry_pos else null, exec_count);
}

fn emitBx(a: *Buf, b: ir.Bx, op_idx: usize, op_pc: u32, next_pc: u32, exec_count: usize) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, b.rm) * 4);
    try a.movRR(false, .rcx, .rax);
    try a.shiftRImm8(false, 5, .rcx, 24);
    try a.aluRImm32(false, 7, .rcx, 0xFE);
    const exc_bail = try a.jccForward(.ae);
    try a.testRImm32(.rax, 1);
    const thumb_ok = try a.jccForward(.ne);
    a.patchHere(exc_bail);
    try mem_emit.emitExit(a, op_idx, .fallback, op_pc);
    a.patchHere(thumb_ok);

    if (b.link) try a.movMImm32(.rbx, 14 * 4, next_pc | 1);
    try a.aluRImm32(false, 4, .rax, -2);
    try emitChainToReg(a, exec_count);
}

fn emitChainToConst(a: *Buf, target_pc: u32, self_loop_pos: ?usize, exec_count: usize) x86.Error!void {
    if (self_loop_pos) |loop_pos| {
        try a.aluRImm32(true, 5, .r13, @intCast(exec_count));
        try a.jmpRel32(loop_pos);
        return;
    }
    try a.movRImm32(.rax, target_pc);
    try emitChainToReg(a, exec_count);
}

fn emitChainToReg(a: *Buf, exec_count: usize) x86.Error!void {
    try a.aluRImm32(true, 5, .r13, @intCast(exec_count));
    try a.movRR(false, .rcx, .rax);
    try a.shiftRImm8(false, 5, .rcx, 1);
    try a.movRR(false, .rdx, .rax);
    try a.shiftRImm8(false, 5, .rdx, 11);
    try a.aluRR(false, 0x31, .rcx, .rdx);
    try a.aluRImm32(false, 4, .rcx, @intCast(trampoline.dispatch_count - 1));
    try a.shiftRImm8(false, 4, .rcx, 4);
    try x86_ext.cmpRMSib(a, .rax, .rbp, .rcx, 0, 0);
    const miss = try a.jccForward(.ne);
    try x86_ext.movRMSib(a, true, .rdx, .rbp, .rcx, 0, 8);
    try a.jmpReg(.rdx);

    a.patchHere(miss);
    try a.movMImm32(.rbx, @intCast(off.exit_reason), @backingInt(trampoline.ExitReason.block_miss));
    try a.movMR(false, .rbx, @intCast(off.exit_pc), .rax);
    try a.movMR(false, .rbx, @intCast(off.regs + 15 * 4), .rax);
    try a.movRM(true, .rdx, .rbx, @intCast(off.exit_stub_ptr));
    try a.jmpReg(.rdx);
}

// --- tests ---

test "emit_x86_64 emits trampoline entry, exit stub, and self-loop block" {
    var raw: [1024]u8 = undefined;
    var a = Buf.init(&raw);
    try emitTrampolineEntry(&a);
    try emitExitStub(&a);
    const blk_start = a.pos();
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
    try std.testing.expect(a.pos() > blk_start);
}
