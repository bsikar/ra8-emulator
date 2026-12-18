//! Exception return: what a branch to an EXC_RETURN value does in Handler
//! mode. The frame comes off the stack EXC_RETURN names, the registers and
//! xPSR it held come back, and the processor resumes in the mode it names.
const std = @import("std");

const bus = @import("../bus.zig");
const callee = @import("callee.zig");
const Cpu = @import("../cpu.zig").Cpu;
const exc_return = @import("exc_return.zig");
const fp_frame = @import("fp/frame.zig");
const Fpscr = @import("../fpu/fpscr.zig").Fpscr;
const frame = @import("frame.zig");
const regs_mod = @import("../regs.zig");
const stack_fault = @import("stack_fault.zig");
const Vpr = @import("../mve/predicate.zig").Vpr;

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

/// SecureReturn: a Non-secure handler named a Secure exception (EXC_RETURN.ES
/// set), which the core takes as SecureFault INVER (RA8EMU-472).
pub const Error = bus.Error || stack_fault.UnstackError || error{ InvalidReturn, Integrity, SecureReturn };

/// The xPSR bits a return restores: the flags, ICI/IT, T, GE and IPSR.
/// Bit 9 is the frame's realignment marker, not state.
pub const restored: u32 = 0xFF0F_FDFF;

pub fn from(cpu: *Cpu, value: u32) Error!void {
    const target = exc_return.decode(value) orelse return error.InvalidReturn;
    if (target.secure and cpu.banked.current == .non_secure) return error.SecureReturn;
    // The return is made in the state the exception was taken to, then
    // switches to the state whose stack holds the frame (S).
    if (target.secure != (cpu.banked.current == .secure)) return error.InvalidReturn;
    clearFaultmask(cpu);
    cpu.banked.switchTo(&cpu.regs, if (target.secure_stack) .secure else .non_secure);
    const r = &cpu.regs;
    cpu.exclusive = null;
    stack_fault.beginReturn(cpu, target.thread);
    defer stack_fault.end(cpu);
    const use_psp = frameUsesPsp(r, target);
    const at = try popHidden(cpu, target, if (use_psp) r.psp else r.msp);
    const popped = try popFrame(cpu, target, at);
    const f = popped.frame;
    // Returning to Thread mode with an exception number stacked, or to
    // Handler mode with none, is an INVPC UsageFault.
    if (target.thread != (f[frame.slot.xpsr] & regs_mod.xpsr_bits.ipsr == 0)) return error.InvalidReturn;
    if (use_psp) r.setPsp(popped.sp) else r.setMsp(popped.sp);
    restoreSpsel(cpu, target);
    restoreRegs(r, f, target.fp);
    cpu.event = true;
}

/// Exception return clears FAULTMASK in the returning exception's bank,
/// except when returning from NMI (DDI0553 ExceptionReturn).
fn clearFaultmask(cpu: *Cpu) void {
    if (cpu.active.running()) |returning| {
        if (returning.number != 2) cpu.regs.faultmask = 0;
    }
}

fn popHidden(cpu: *Cpu, target: exc_return.Target, sp: u32) Error!u32 {
    if (!target.secure_stack or target.secure) return sp;
    const hidden = callee.pop(cpu.bus, sp, target.fp) catch |err| switch (err) {
        error.Integrity => return error.Integrity,
        else => return stack_fault.unstackError(cpu),
    };
    for (hidden.callee, 4..) |word, i| {
        cpu.regs.low[i] = word;
    }
    return hidden.sp;
}

fn popFrame(cpu: *Cpu, target: exc_return.Target, at: u32) Error!frame.Popped {
    if (!target.fp) {
        if (cpu.fp.context.fpccr.clronret == 1) clearCallerSaved(cpu);
        return frame.pop(cpu.bus, at) catch return stack_fault.unstackError(cpu);
    }
    const ts = target.secure_stack and cpu.fp.context.fpccr.ts == 1;
    const ext = fp_frame.pop(cpu.bus, at, ts) catch return stack_fault.unstackError(cpu);
    if (target.thread != (ext.frame[frame.slot.xpsr] & regs_mod.xpsr_bits.ipsr == 0)) return error.InvalidReturn;
    if (cpu.fp.context.fpccr.lspact == 1) {
        // Lazy stacking never triggered: the handler ran no FP instruction,
        // so the registers still hold this context (RA8EMU-163).
        cpu.fp.context.fpccr.lspact = 0;
    } else restoreFp(cpu, ext.fp);
    return .{ .frame = ext.frame, .sp = ext.sp };
}

fn restoreRegs(r: *regs_mod.Regs, f: frame.Frame, fp: bool) void {
    const fpca = regs_mod.control_bits.fpca;
    r.control = if (fp) r.control | fpca else r.control & ~fpca;
    for (0..4) |i| {
        r.low[i] = f[i];
    }
    r.low[12] = f[frame.slot.r12];
    r.lr = f[frame.slot.lr];
    r.pc = f[frame.slot.return_address] & ~@as(u32, 1);
    r.xpsr = f[frame.slot.xpsr] & restored;
}

/// Stack selection for the unstacked frame in state S (DDI0553 B3.19):
/// when S == ES, EXC_RETURN.SPSEL selects PSP vs MSP; when S != ES,
/// CONTROL[S].SPSEL was never cleared on entry and selects the stack in S.
fn frameUsesPsp(r: *const regs_mod.Regs, target: exc_return.Target) bool {
    if (target.secure == target.secure_stack) return target.psp;
    return target.thread and (r.control & regs_mod.control_bits.spsel != 0);
}

/// Restore CONTROL[ES].SPSEL from EXC_RETURN.SPSEL (DDI0553 B3.19).
/// `cpu.banked.current` is already state S, so when S != ES the exception's
/// bank is parked in `cpu.banked.other` and CONTROL[S].SPSEL stays untouched.
fn restoreSpsel(cpu: *Cpu, target: exc_return.Target) void {
    const spsel = regs_mod.control_bits.spsel;
    const slot: *u32 = if (target.secure == target.secure_stack)
        &cpu.regs.control
    else
        &cpu.banked.other.control;
    slot.* = if (target.psp) slot.* | spsel else slot.* & ~spsel;
}

/// FPCCR.CLRONRET on a return that restores no FP context: S0-S15, FPSCR
/// and VPR are cleared so the handler's values do not reach the code it
/// returns to (RA8EMU-165). A return with FType clear restores them from
/// the frame, or with LSPACT set they still hold the interrupted context,
/// so neither clears.
fn clearCallerSaved(cpu: *Cpu) void {
    if (cpu.fp.context.fpccr.lspact == 1) return;
    for (0..16) |i| {
        cpu.fp.bank.writeS(@intCast(i), 0);
    }
    cpu.fp.fpscr = Fpscr.fromBits(0);
    cpu.fp.vpr = vprFrom(0);
}

fn restoreFp(cpu: *Cpu, fp: fp_frame.Fp) void {
    for (fp.s, 0..) |word, i| {
        cpu.fp.bank.writeS(@intCast(i), word);
    }
    if (fp.high) |high| for (high, 16..) |word, i| {
        cpu.fp.bank.writeS(@intCast(i), word);
    };
    cpu.fp.fpscr = Fpscr.fromBits(fp.fpscr);
    if (cpu.profile.mve) cpu.fp.vpr = vprFrom(fp.vpr);
}

/// VPR as an extended-frame return restores it: bits 31:24 are reserved.
fn vprFrom(word: u32) Vpr {
    var vpr: Vpr = @bitCast(word);
    vpr.reserved = 0;
    return vpr;
}

const test_regs = chip_root.core.cpu.regs;

const svc: u16 = 0xDF00;

const bx_lr: u16 = 0x4770;

const pop_pc: u16 = 0xBD00;

fn program(ram: *fixture.Ram, handler: u16) void {
    ram.putHalf(fixture.code, svc);
    ram.putHalf(fixture.code + 2, 0xBF00); // nop
    ram.putHalf(fixture.handler, handler);
}

test "SVC then BX LR comes back to the next instruction with everything restored" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[2] = 0x22;
    cpu.regs.xpsr |= 0x2000_0000; // C
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expect(cpu.regs.handlerMode());
    cpu.regs.low[2] = 0xDEAD;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    try std.testing.expect(!cpu.regs.handlerMode());
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0x22), cpu.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 0x2000_0000), cpu.regs.xpsr & 0xF800_0000);
    try std.testing.expectEqual(@as(?u32, null), cpu.regs.exc_return);
    try std.testing.expectEqual(@as(u64, 2), cpu.retired);
}

test "a realigned frame gives the stack back its odd word" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    cpu.regs.msp = fixture.msp_top - 4;
    _ = cpu.step();
    try std.testing.expectEqual(fixture.msp_top - 0x28, cpu.regs.msp);
    _ = cpu.step();
    try std.testing.expectEqual(fixture.msp_top - 4, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & (1 << 9));
}

test "a return to the PSP restores it and selects it again" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    cpu.regs.psp = fixture.psp_top;
    cpu.regs.control |= test_regs.control_bits.spsel;
    _ = cpu.step();
    _ = cpu.step();
    try std.testing.expectEqual(fixture.psp_top, cpu.regs.psp);
    try std.testing.expect(cpu.regs.usesPsp());
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
}

test "POP into the PC returns the same way" {
    var ram: fixture.Ram = .{};
    program(&ram, pop_pc);
    var cpu = try fixture.boot(&ram);
    _ = cpu.step();
    // The handler pushed LR; put it on the stack the way PUSH {LR} would.
    cpu.regs.msp -= 4;
    ram.putWord(cpu.regs.msp, cpu.regs.lr);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.msp);
}

const usage_handler: u32 = fixture.base + 0x1C0;

/// Return from the SVC handler to `value` and expect INVPC tail-chained.
fn expectInvpc(value: u32) !void {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    ram.putWord(fixture.base + 6 * 4, usage_handler | 1);
    ram.putWord(chip_root.core.memmap.scb.shcsr, 1 << 18);
    var cpu = try fixture.boot(&ram);
    _ = cpu.step();
    const frame_at = cpu.regs.msp;
    cpu.regs.lr = value;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(usage_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(@as(u32, 1 << 18), ram.word(chip_root.core.memmap.scb.cfsr));
    try std.testing.expectEqual(0xF000_0000 +% value, cpu.regs.lr);
    // No new frame: the refused one is still where the return found it.
    try std.testing.expectEqual(frame_at, cpu.regs.msp);
    try std.testing.expectEqual(@as(u9, 6), cpu.active.running().?.number);
}

test "an EXC_RETURN the core cannot honour tail-chains INVPC" {
    try expectInvpc(0xFFFF_FFF8); // Non-secure exception on a Secure stack: needs the callee frame
}

test "a frame whose IPSR contradicts the return mode tail-chains INVPC" {
    try expectInvpc(0xFFFF_FFF1); // Handler mode, but the frame came from Thread
}

test "a refused return with FAULTMASK set locks up and stops the core" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    _ = cpu.step();
    cpu.regs.faultmask = 1;
    cpu.regs.lr = 0xFFFF_FFF8;
    try std.testing.expectEqual(fixture.handler, cpu.step().?.invalid_return);
}

test "a branch to 0xFFxxxxxx in Thread mode is a plain branch" {
    var regs_file: test_regs.Regs = .{};
    regs_file.bxWritePc(0xFFFF_FFF9);
    try std.testing.expectEqual(@as(?u32, null), regs_file.exc_return);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF8), regs_file.pc);
}

test "an FP frame comes back with S0-S15, FPSCR and FPCA restored" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    cpu.fp.context.fpccr.lspen = 0;
    cpu.regs.control |= test_regs.control_bits.fpca;
    for (0..16) |i| {
        cpu.fp.bank.writeS(@intCast(i), 0x4000_0000 + @as(u32, @intCast(i)));
    }
    cpu.fp.fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0x0300_0000);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.msp_top - 0x68, cpu.regs.msp);
    // The handler clobbers the caller-saved FP registers.
    for (0..16) |i| {
        cpu.fp.bank.writeS(@intCast(i), 0);
    }
    cpu.fp.fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.msp);
    try std.testing.expect(cpu.regs.control & test_regs.control_bits.fpca != 0);
    for (0..16) |i| {
        try std.testing.expectEqual(0x4000_0000 + @as(u32, @intCast(i)), cpu.fp.bank.readS(@intCast(i)));
    }
    try std.testing.expectEqual(@as(u32, 0x0300_0000), cpu.fp.fpscr.bits());
}

test "a basic-frame return leaves FPCA clear" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    _ = cpu.step();
    _ = cpu.step();
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_regs.control_bits.fpca);
}

test "a Non-secure exception enters and returns without leaving its state" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    cpu.banked.current = .non_secure;
    _ = cpu.step();
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFB8), cpu.regs.lr);
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 2, cpu.regs.pc);
    try std.testing.expect(!cpu.regs.handlerMode());
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.msp);
}

test "a Non-secure EXC_RETURN from Secure state is not a return the core takes" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    var cpu = try fixture.boot(&ram);
    _ = cpu.step();
    cpu.regs.lr = 0xFFFF_FFB8;
    _ = cpu.step();
    try std.testing.expect(cpu.regs.pc != fixture.code + 2);
    try std.testing.expect(cpu.regs.handlerMode());
}

test "a Non-secure handler returning to a Secure exception tail-chains SecureFault INVER" {
    var ram: fixture.Ram = .{};
    program(&ram, bx_lr);
    const secure_handler: u32 = fixture.base + 0x1E0;
    ram.putWord(fixture.base + 7 * 4, secure_handler | 1);
    ram.putWord(chip_root.core.memmap.scb.shcsr, 1 << 19);
    var cpu = try fixture.boot(&ram);
    cpu.banked.current = .non_secure;
    _ = cpu.step();
    const frame_at = cpu.regs.msp;
    const value: u32 = 0xFFFF_FFB9; // ES set: names a Secure exception
    cpu.regs.lr = value;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(secure_handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(@as(u32, 1 << 2), ram.word(0xE000_EDE4));
    try std.testing.expectEqual(0xF000_0000 +% value, cpu.regs.lr);
    try std.testing.expectEqual(.secure, cpu.banked.current);
    try std.testing.expectEqual(@as(u9, 7), cpu.active.running().?.number);
    try std.testing.expectEqual(@as(u32, 1), cpu.secure_faults);
    // No new frame: the refused one stays on the Non-secure stack.
    try std.testing.expectEqual(frame_at, cpu.banked.other.msp);
}
