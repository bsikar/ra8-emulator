//! Exception return: what a branch to an EXC_RETURN value does in Handler
//! mode. The frame comes off the stack EXC_RETURN names, the registers and
//! xPSR it held come back, and the processor resumes in the mode it names.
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
