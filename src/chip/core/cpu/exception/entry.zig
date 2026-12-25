//! Exception entry: stack the basic frame on the stack in use, leave
//! EXC_RETURN in LR, and branch to the handler the vector table names, in
//! Handler mode on the Main stack.
//!
//! R0-R3 and R12 are left as they were (the architecture makes them
//! UNKNOWN). Whether an exception may be taken at all, and the active stack,
//! are dispatch.zig's; this is only the architectural entry sequence.
const std = @import("std");

const bus = @import("../bus.zig");
const callee = @import("callee.zig");
const Cpu = @import("../cpu.zig").Cpu;
const exc_return = @import("exc_return.zig");
const fp_frame = @import("fp/frame.zig");
const fp_ready = @import("fp/ready.zig");
const frame = @import("frame.zig");
const memmap = @import("../../memmap.zig");
const regs_mod = @import("../regs.zig");
const stack_fault = @import("stack_fault.zig");
const stack_pointers = @import("../stack_pointers.zig");
const State = @import("../../banked.zig").State;
const sysreg = @import("../sysreg.zig");
const target = @import("target.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

/// EPSR.ICI/IT and B; exception entry clears each from live xPSR.
const it_bits: u32 = (0x3 << 25) | (0x3F << 10) | regs_mod.xpsr_bits.bti;

pub const Number = u9;

pub const Result = struct {
    overflow: bool,
    from: State,
    failed: ?stack_fault.Failure = null,
};

/// Take an exception directly. Dispatch uses takeDetailed to route any
/// derived stacking fault; callers that enter a known-good test frame only
/// need the stack-limit result.
pub fn take(cpu: *Cpu, number: Number, return_address: u32) bus.Error!bool {
    return (try takeDetailed(cpu, number, return_address)).overflow;
}

/// Take exception `number`, retaining whether moving its frame faulted.
pub fn takeDetailed(cpu: *Cpu, number: Number, return_address: u32) bus.Error!Result {
    const r = &cpu.regs;
    cpu.exclusive = null;
    const from_secure = cpu.banked.current == .secure;
    const to_secure = target.secure(cpu, number);
    const handler = try handlerOf(cpu, number);
    const stacked: frame.Frame = .{
        r.low[0],  r.low[1], r.low[2],       r.low[3],
        r.low[12], r.lr,     return_address, r.xpsr,
    };
    const fp = r.control & regs_mod.control_bits.fpca != 0;
    const from = entryTarget(cpu, from_secure, to_secure, fp);
    // FPCCR.TS: a Secure FP context also stacks S16-S31 (RA8EMU-165).
    const ts = fp and from_secure and cpu.fp.context.fpccr.ts == 1;
    const size = if (fp) fp_frame.sizeFor(ts) else frame.size;
    const at = frameAddress(r.sp(), size);
    const limit = r.spLimit();
    const extra = if (from_secure and !to_secure) callee.size else 0;
    const overflow = !stack_pointers.limitIgnored(cpu, number) and
        r.spUnderflows(size +% (r.sp() & 4) +% extra);
    const failed = pushEntryFrame(cpu, number, stacked, at, limit, overflow, from_secure, to_secure, fp, ts);
    if (from_secure and !to_secure and (overflow or failed != null)) scrubSecure(cpu, ts);
    r.lr = exc_return.forEntry(from);
    cpu.banked.switchTo(r, if (to_secure) .secure else .non_secure);
    r.control &= ~(regs_mod.control_bits.spsel | regs_mod.control_bits.fpca);
    land(cpu, number, handler);
    return .{ .overflow = overflow, .from = if (from_secure) .secure else .non_secure, .failed = failed };
}

fn pushEntryFrame(
    cpu: *Cpu,
    number: Number,
    stacked: frame.Frame,
    at: u32,
    limit: u32,
    overflow: bool,
    from_secure: bool,
    to_secure: bool,
    fp: bool,
    ts: bool,
) ?stack_fault.Failure {
    const r = &cpu.regs;
    if (overflow) {
        // DDI0553 B3.21: exception entry sets SP to the limit and does not
        // push frame words below it. Dispatch selects the derived STKOF.
        r.setSp(limit);
        cpu.active.stack_hwm.observe(r.msp, r.psp);
        if (fp and cpu.fp.context.fpccr.lspen == 1) armLazy(cpu, at, from_secure, true);
        return null;
    }
    var failed: ?stack_fault.Failure = null;
    stack_fault.beginEntry(cpu, number);
    defer stack_fault.end(cpu);
    const pushed = (if (fp)
        pushFp(cpu, stacked, from_secure, ts)
    else
        frame.push(cpu.bus, r.sp(), stacked)) catch blk: {
        failed = stack_fault.failure(cpu);
        break :blk at;
    };
    r.setSp(pushed);
    cpu.active.stack_hwm.observe(r.msp, r.psp);
    if (failed == null and from_secure and !to_secure) hideSecure(cpu, fp, ts) catch {
        failed = stack_fault.failure(cpu);
    };
    return failed;
}

/// Build EXC_RETURN fields for an entry. Per DDI0553 B3.19, EXC_RETURN.SPSEL
/// records CONTROL[ES].SPSEL (the target exception's Security state), not the
/// interrupted state's SPSEL.
fn entryTarget(cpu: *const Cpu, from_secure: bool, to_secure: bool, fp: bool) exc_return.Target {
    const r = &cpu.regs;
    const target_state: State = if (to_secure) .secure else .non_secure;
    const target_spsel = if (from_secure == to_secure)
        r.usesPsp()
    else
        cpu.banked.bank(r, target_state).control & regs_mod.control_bits.spsel != 0;
    return .{
        .thread = !r.handlerMode(),
        .psp = target_spsel,
        .fp = fp,
        .secure = to_secure,
        .secure_stack = from_secure,
    };
}

/// A Non-secure exception over Secure code: stack R4-R11 under the
/// integrity signature on the Secure stack, then clear R0-R12 so the
/// Non-secure handler sees none of them (DDI0553 B3.19).
/// With FPCCR.TS an eagerly stacked Secure FP context is cleared too:
/// S0-S31 and FPSCR (RA8EMU-165).
fn hideSecure(cpu: *Cpu, fp: bool, ts: bool) bus.Error!void {
    const r = &cpu.regs;
    var saved: callee.Callee = undefined;
    for (&saved, 4..) |*word, i| {
        word.* = r.low[i];
    }
    r.setSp(try callee.push(cpu.bus, r.sp(), saved, fp));
    scrubSecure(cpu, ts);
}

fn scrubSecure(cpu: *Cpu, ts: bool) void {
    for (0..13) |i| {
        cpu.regs.low[i] = 0;
    }
    if (ts and cpu.fp.context.fpccr.lspact == 0) {
        for (0..32) |i| {
            cpu.fp.bank.writeS(@intCast(i), 0);
        }
        cpu.fp.fpscr = @TypeOf(cpu.fp.fpscr).fromBits(0);
    }
}

fn frameAddress(sp: u32, size: u32) u32 {
    return (sp -% size) & ~(sp & 4);
}

/// The extended frame. With FPCCR.LSPEN clear it goes out whole. With it
/// set only the basic words are written: FPCAR names the reserved FP space
/// and UpdateFPCCR records LSPACT, USER, THREAD, S and the *RDY bits
/// (fp_ready.zig), so the first FP instruction in the handler writes the
/// context (fpu/lazy.zig, RA8EMU-163).
fn pushFp(cpu: *Cpu, stacked: frame.Frame, secure: bool, ts: bool) bus.Error!u32 {
    const r = &cpu.regs;
    const ctx = &cpu.fp.context;
    if (ctx.fpccr.lspen == 0) return fp_frame.push(cpu.bus, r.sp(), stacked, fpContext(cpu, ts));
    const at = try fp_frame.reserve(cpu.bus, r.sp(), stacked, ts);
    armLazy(cpu, at, secure, false);
    return at;
}

/// UpdateFPCCR for a lazy entry whose frame starts at `at`: FPCAR, LSPACT,
/// USER, THREAD, S, SPLIMVIOL and the *RDY bits.
fn armLazy(cpu: *Cpu, at: u32, secure: bool, violated: bool) void {
    const r = &cpu.regs;
    const ctx = &cpu.fp.context;
    ctx.writeFpcar(at +% frame.size);
    ctx.fpccr.lspact = 1;
    ctx.fpccr.user = @intFromBool(!sysreg.privileged(r));
    ctx.fpccr.thread = @intFromBool(!r.handlerMode());
    ctx.fpccr.s = @intFromBool(secure);
    ctx.fpccr.splimviol = @intFromBool(violated);
    fp_ready.record(cpu, &ctx.fpccr);
}

/// S0-S15, FPSCR and, with MVE, VPR as the eager extended frame stacks
/// them, and S16-S31 when `ts`.
fn fpContext(cpu: *const Cpu, ts: bool) fp_frame.Fp {
    const vpr: u32 = if (cpu.profile.mve) @bitCast(cpu.fp.vpr) else 0;
    var fp: fp_frame.Fp = .{ .s = undefined, .fpscr = cpu.fp.fpscr.bits(), .vpr = vpr };
    for (&fp.s, 0..) |*s, i| {
        s.* = cpu.fp.bank.readS(@intCast(i));
    }
    if (ts) {
        var high: [16]u32 = undefined;
        for (&high, 16..) |*s, i| {
            s.* = cpu.fp.bank.readS(@intCast(i));
        }
        fp.high = high;
    }
    return fp;
}

/// Redirect an in-progress entry to a derived exception without stacking
/// again. LR already contains EXC_RETURN for the interrupted context.
pub fn retarget(cpu: *Cpu, number: Number, from_state: State) bus.Error!void {
    const was = cpu.banked.current;
    cpu.banked.current = from_state;
    const to_secure = target.secure(cpu, number);
    const handler = handlerOf(cpu, number) catch |err| {
        cpu.banked.current = was;
        return err;
    };
    cpu.banked.current = was;
    const next_state: State = if (to_secure) .secure else .non_secure;
    retargetSpsel(cpu, was, next_state);
    const es = exc_return.bits.es;
    cpu.regs.lr = if (to_secure) cpu.regs.lr | es else cpu.regs.lr & ~es;
    cpu.banked.switchTo(&cpu.regs, next_state);
    cpu.regs.control &= ~(regs_mod.control_bits.spsel | regs_mod.control_bits.fpca);
    land(cpu, number, handler);
}

fn retargetSpsel(cpu: *Cpu, was: State, next_state: State) void {
    if (was == next_state) return;
    const spsel_bit = exc_return.bits.spsel;
    const ctrl_spsel = regs_mod.control_bits.spsel;
    if (cpu.regs.lr & spsel_bit != 0) cpu.regs.control |= ctrl_spsel;
    const next_spsel = cpu.banked.bank(&cpu.regs, next_state).control & ctrl_spsel != 0;
    cpu.regs.lr = if (next_spsel) cpu.regs.lr | spsel_bit else cpu.regs.lr & ~spsel_bit;
}

/// Take exception `number` without stacking a frame, with `lr` as the link
/// value: a fault raised by a failed exception return, whose frame is still
/// on the stack where the return found it.
pub fn chain(cpu: *Cpu, number: Number, lr: u32) bus.Error!void {
    cpu.exclusive = null;
    const handler = try cpu.bus.readWord(vectorTable(cpu) +% @as(u32, number) * 4);
    cpu.regs.lr = lr;
    cpu.regs.control &= ~(regs_mod.control_bits.spsel | regs_mod.control_bits.fpca);
    land(cpu, number, handler);
}

/// IPSR, EPSR.T and the PC for a handler about to run. Entry also sets the
/// event register.
fn land(cpu: *Cpu, number: Number, handler: u32) void {
    const r = &cpu.regs;
    cpu.event = true;
    r.xpsr = (r.xpsr & ~(it_bits | regs_mod.xpsr_bits.ipsr)) | number;
    const thumb = regs_mod.xpsr_bits.thumb;
    r.xpsr = if (handler & 1 != 0) r.xpsr | thumb else r.xpsr & ~thumb;
    r.pc = handler & ~@as(u32, 1);
}

/// The handler for `number` in the vector table of the state it is taken
/// to: VTOR reads through the bus as the running state sees it, so the
/// state is set for the read and put back.
pub fn handlerOf(cpu: *Cpu, number: Number) bus.Error!u32 {
    const was = cpu.banked.current;
    cpu.banked.current = if (target.secure(cpu, number)) State.secure else State.non_secure;
    defer cpu.banked.current = was;
    return cpu.bus.readWord(vectorTable(cpu) +% @as(u32, number) * 4);
}

/// VTOR as the firmware set it, or the table the core reset from while
/// nothing answers at VTOR or it still reads zero.
fn vectorTable(cpu: *const Cpu) u32 {
    if (cpu.profile.init_vtor != null) {
        return cpu.bus.readWord(memmap.scb.vtor) catch cpu.vtor;
    }
    const vtor = cpu.bus.readWord(memmap.scb.vtor) catch 0;
    return if (vtor != 0) vtor else cpu.vtor;
}

const test_regs = chip_root.core.cpu.regs;

const entry = @This();

const test_memmap = chip_root.core.memmap;

const stkof: u32 = 1 << 20;

const usage_fault_enable: u32 = 1 << 18;

const shcsr_usage_pending: u32 = 1 << 12;

const dispatch = chip_root.core.cpu.exception.dispatch;

const ExceptionSource = chip_root.core.cpu.exception.source.Source;

const ActiveEntry = chip_root.core.cpu.exception.active.Entry;

const test_bus = chip_root.core.cpu.bus;

const PendingException = struct {
    pending: bool = true,
    active: bool = false,
    taken_count: u32 = 0,

    fn source(self: *PendingException) ExceptionSource {
        return .{ .ctx = self, .vtable = &.{ .winner = winner, .taken = taken, .returned = returned } };
    }

    fn winner(ctx: *anyopaque, _: test_bus.Bus) test_bus.Error!?ActiveEntry {
        const self: *PendingException = @ptrCast(@alignCast(ctx));
        return if (self.pending) .{ .number = 16, .priority = 0xFF } else null;
    }

    fn taken(ctx: *anyopaque, _: test_bus.Bus, number: u9) test_bus.Error!void {
        const self: *PendingException = @ptrCast(@alignCast(ctx));
        if (number == 16) {
            self.pending = false;
            self.active = true;
            self.taken_count += 1;
        }
    }

    fn returned(ctx: *anyopaque, _: test_bus.Bus, number: u9) test_bus.Error!void {
        const self: *PendingException = @ptrCast(@alignCast(ctx));
        if (number == 16) self.active = false;
    }
};

test "entry from Thread mode on the MSP stacks the frame and runs the handler" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.low[0] = 0xA0;
    cpu.regs.low[12] = 0xC0;
    cpu.regs.lr = 0x2000_0141;
    cpu.regs.xpsr |= 0x8000_0000 | (0x3 << 25) | (0x2 << 10); // N, plus IT state
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    const sp = fixture.msp_top - 0x20;
    try std.testing.expectEqual(sp, cpu.regs.msp);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF9), cpu.regs.lr);
    try std.testing.expectEqual(@as(u32, 11), cpu.regs.xpsr & test_regs.xpsr_bits.ipsr);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & entry.it_bits);
    try std.testing.expect(cpu.regs.xpsr & test_regs.xpsr_bits.thumb != 0);
    try std.testing.expect(cpu.regs.xpsr & 0x8000_0000 != 0);
    try std.testing.expectEqual(@as(u32, 0xA0), ram.word(sp));
    try std.testing.expectEqual(@as(u32, 0xC0), ram.word(sp + 16));
    try std.testing.expectEqual(@as(u32, 0x2000_0141), ram.word(sp + 20));
    try std.testing.expectEqual(@as(u32, 0x2000_0102), ram.word(sp + 24));
    try std.testing.expect(ram.word(sp + 28) & entry.it_bits != 0);
}

test "entry from Thread mode on the PSP stacks there and switches to the MSP" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.psp = fixture.psp_top;
    cpu.regs.control |= test_regs.control_bits.spsel;
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    try std.testing.expectEqual(fixture.psp_top - 0x20, cpu.regs.psp);
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFD), cpu.regs.lr);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_regs.control_bits.spsel);
    try std.testing.expectEqual(fixture.msp_top, cpu.regs.sp());
}

test "entry from Handler mode nests on the MSP" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.xpsr |= 14; // in PendSV
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF1), cpu.regs.lr);
    try std.testing.expectEqual(@as(u32, 14), ram.word(cpu.regs.msp + 28) & test_regs.xpsr_bits.ipsr);
}

test "an unreadable vector leaves the registers alone" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.vtor = 0x1000_0000;
    const before = cpu.regs;
    try std.testing.expectError(error.Unmapped, entry.take(&cpu, 11, 0x2000_0102));
    try std.testing.expectEqual(before, cpu.regs);
}

test "the table the core reset from stands in while nothing answers at VTOR" {
    var ram: fixture.Ram = .{};
    const cpu = try fixture.boot(&ram);
    try std.testing.expectEqual(fixture.base, entry.vectorTable(&cpu));
}

test "entry with an FP context stacks the extended frame and clears FPCA" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.fp.context.fpccr.lspen = 0;
    cpu.regs.control |= test_regs.control_bits.fpca;
    for (0..16) |i| {
        cpu.fp.bank.writeS(@intCast(i), 0x4000_0000 + @as(u32, @intCast(i)));
    }
    cpu.fp.bank.writeS(16, 0xDEAD_BEEF);
    cpu.fp.fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr.fromBits(0x0300_0000);
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    const sp = fixture.msp_top - 0x68;
    try std.testing.expectEqual(sp, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFE9), cpu.regs.lr);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_regs.control_bits.fpca);
    try std.testing.expectEqual(@as(u32, 0x2000_0102), ram.word(sp + 0x18));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), ram.word(sp + 0x20));
    try std.testing.expectEqual(@as(u32, 0x4000_000F), ram.word(sp + 0x5C));
    try std.testing.expectEqual(@as(u32, 0x0300_0000), ram.word(sp + 0x60));
    // S16 is not part of this frame; the Secure extension is RA8EMU-165.
    try std.testing.expectEqual(@as(u32, 0), ram.word(sp + 0x64));
}

test "lazy entry reserves the FP space, names it in FPCAR and sets LSPACT" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.control |= test_regs.control_bits.fpca;
    cpu.fp.bank.writeS(0, 0x4000_0000);
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    const sp = fixture.msp_top - 0x68;
    try std.testing.expectEqual(sp, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFE9), cpu.regs.lr);
    try std.testing.expectEqual(@as(u32, 0x2000_0102), ram.word(sp + 0x18));
    // S0 is not written yet: the first FP op in the handler does that.
    try std.testing.expectEqual(@as(u32, 0), ram.word(sp + 0x20));
    const fpccr = cpu.fp.context.fpccr;
    try std.testing.expectEqual(sp + 0x20, cpu.fp.context.fpcar);
    try std.testing.expectEqual(@as(u1, 1), fpccr.lspact);
    try std.testing.expectEqual(@as(u1, 1), fpccr.thread);
    try std.testing.expectEqual(@as(u1, 0), fpccr.user);
    try std.testing.expectEqual(@intFromBool(cpu.banked.current == .secure), fpccr.s);
}

test "entry without an FP context keeps the basic frame and FType set" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.fp.bank.writeS(0, 0x4000_0000);
    _ = try entry.take(&cpu, 11, 0x2000_0102);
    try std.testing.expectEqual(fixture.msp_top - 0x20, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF9), cpu.regs.lr);
}

test "an SVC inside an IT block: entry clears ITSTATE, the frame keeps it, return restores it" {
    var ram: fixture.Ram = .{};
    // itt ne ; svc #0 ; movs r0, #1 (movne inside the block)
    ram.putWord(fixture.code, 0xDF00_BF1C);
    ram.putHalf(fixture.code + 4, 0x2001);
    ram.putHalf(fixture.handler, 0x4770); // bx lr
    var cpu = try fixture.boot(&ram);
    const it_state = chip_root.core.cpu.it_state;
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.xpsr & entry.it_bits);
    // The SVC moved the block on: NE with one instruction left.
    try std.testing.expectEqual(@as(u8, 0x18), it_state.get(ram.word(cpu.regs.sp() + 28)));
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(fixture.code + 4, cpu.regs.pc);
    try std.testing.expectEqual(@as(u8, 0x18), it_state.get(cpu.regs.xpsr));
    try std.testing.expectEqual(@as(?chip_root.core.cpu.cpu.Stop, null), cpu.step());
    try std.testing.expectEqual(@as(u32, 1), cpu.regs.low[0]);
    try std.testing.expectEqual(@as(u8, 0), it_state.get(cpu.regs.xpsr));
}

test "exception entry crossing PSPLIM raises derived STKOF UsageFault" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, usage_fault_enable);
    ram.putWord(test_memmap.scb.shpr1, 0x0000_0000);
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    ram.putWord(fixture.base + 6 * 4, fixture.handler | 1);
    var cpu = try fixture.boot(&ram);
    var pending: PendingException = .{};
    cpu.source = pending.source();
    const limit = fixture.psp_top - 16;
    cpu.regs.control |= test_regs.control_bits.spsel;
    cpu.regs.psp = fixture.psp_top;
    cpu.regs.psplim = limit;

    try dispatch.enter(&cpu, .{ .number = 16, .priority = 0xFF }, fixture.code);
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.xpsr & test_regs.xpsr_bits.ipsr);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(limit, cpu.regs.psp);
    try std.testing.expectEqual(stkof, ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFD), cpu.regs.lr);
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
    try std.testing.expectEqual(@as(u9, 6), cpu.active.running().?.number);
    try std.testing.expect(pending.pending);
    try std.testing.expect(!pending.active);
    try std.testing.expectEqual(@as(u32, 0), pending.taken_count);
}

test "exception entry crossing MSPLIM raises derived STKOF UsageFault" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, usage_fault_enable);
    ram.putWord(test_memmap.scb.shpr1, 0x0000_0000);
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    ram.putWord(fixture.base + 6 * 4, fixture.handler | 1);
    var cpu = try fixture.boot(&ram);
    var pending: PendingException = .{};
    cpu.source = pending.source();
    const limit = fixture.msp_top - 16;
    cpu.regs.msplim = limit;

    try dispatch.enter(&cpu, .{ .number = 16, .priority = 0xFF }, fixture.code);
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.xpsr & test_regs.xpsr_bits.ipsr);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(limit, cpu.regs.msp);
    try std.testing.expectEqual(stkof, ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF9), cpu.regs.lr);
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
    try std.testing.expectEqual(@as(u9, 6), cpu.active.running().?.number);
    try std.testing.expect(pending.pending);
    try std.testing.expect(!pending.active);
    try std.testing.expectEqual(@as(u32, 0), pending.taken_count);
}

test "disabled UsageFault escalates entry STKOF to HardFault and leaves IRQ pending" {
    var ram: fixture.Ram = .{};
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    ram.putWord(fixture.base + 3 * 4, fixture.handler | 1);
    var cpu = try fixture.boot(&ram);
    var pending: PendingException = .{};
    cpu.source = pending.source();
    const limit = fixture.msp_top - 16;
    cpu.regs.msplim = limit;

    try dispatch.enter(&cpu, .{ .number = 16, .priority = 0xFF }, fixture.code);
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.xpsr & test_regs.xpsr_bits.ipsr);
    try std.testing.expectEqual(fixture.handler, cpu.regs.pc);
    try std.testing.expectEqual(limit, cpu.regs.msp);
    try std.testing.expectEqual(stkof, ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(@as(u32, 1 << 30), ram.word(test_memmap.scb.hfsr));
    try std.testing.expectEqual(@as(usize, 1), cpu.active.depth);
    try std.testing.expectEqual(@as(u9, 3), cpu.active.running().?.number);
    try std.testing.expect(pending.pending);
    try std.testing.expect(!pending.active);
    try std.testing.expectEqual(@as(u32, 0), pending.taken_count);
}

test "higher-priority original exception leaves STKOF UsageFault pending" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, usage_fault_enable);
    ram.putWord(test_memmap.scb.shpr1, 0x00FF_0000);
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    ram.putWord(fixture.base + 6 * 4, fixture.handler | 1);
    var cpu = try fixture.boot(&ram);
    var pending: PendingException = .{};
    cpu.source = pending.source();
    const limit = fixture.msp_top - 16;
    cpu.regs.msplim = limit;

    try dispatch.enter(&cpu, .{ .number = 16, .priority = 0 }, fixture.code);
    try std.testing.expectEqual(@as(u32, 16), cpu.regs.xpsr & test_regs.xpsr_bits.ipsr);
    try std.testing.expectEqual(@as(u9, 16), cpu.active.running().?.number);
    try std.testing.expect(!pending.pending);
    try std.testing.expect(pending.active);
    try std.testing.expectEqual(@as(u32, 1), pending.taken_count);
    try std.testing.expect(ram.word(test_memmap.scb.shcsr) & shcsr_usage_pending != 0);
}

test "a lazy FP entry over the stack limit records SPLIMVIOL and writes no frame" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.control |= test_regs.control_bits.fpca;
    const limit = fixture.msp_top - 16;
    cpu.regs.msplim = limit;
    try std.testing.expect(try entry.take(&cpu, 11, 0x2000_0102));
    try std.testing.expectEqual(limit, cpu.regs.msp);
    const ctx = cpu.fp.context;
    try std.testing.expectEqual(@as(u1, 1), ctx.fpccr.lspact);
    try std.testing.expectEqual(@as(u1, 1), ctx.fpccr.splimviol);
    try std.testing.expectEqual(fixture.msp_top - 0x68 + 0x20, ctx.fpcar);
    try std.testing.expectEqual(@as(u32, 0), ram.word(fixture.msp_top - 0x68 + 0x18));
}

test "a lazy FP entry inside the limit leaves SPLIMVIOL clear" {
    var ram: fixture.Ram = .{};
    var cpu = try fixture.boot(&ram);
    cpu.regs.control |= test_regs.control_bits.fpca;
    cpu.fp.context.fpccr.splimviol = 1;
    try std.testing.expect(!try entry.take(&cpu, 11, 0x2000_0102));
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.context.fpccr.splimviol);
}

test "Non-secure exception over Secure code counts callee frame toward MSPLIM" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.shcsr, usage_fault_enable);
    ram.putWord(test_memmap.scb.shpr1, 0);
    ram.putWord(fixture.base + 16 * 4, fixture.handler | 1);
    ram.putWord(fixture.base + 6 * 4, fixture.handler | 1);
    ram.putWord(target.itns, 1); // IRQ 0 (exception 16) targets Non-secure
    var cpu = try fixture.boot(&ram);
    // 0x30 bytes fit the 0x20 caller frame alone, but not the 0x28 callee context.
    const limit = fixture.msp_top - 0x30;
    cpu.regs.msplim = limit;
    ram.putWord(limit - 4, 0xCAFE_BABE);

    try dispatch.enter(&cpu, .{ .number = 16, .priority = 0xFF }, fixture.code);
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.xpsr & test_regs.xpsr_bits.ipsr);
    try std.testing.expectEqual(stkof, ram.word(test_memmap.scb.cfsr));
    try std.testing.expectEqual(limit, cpu.regs.msp);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), ram.word(limit - 4));
}

test "CCR.STKOFHFNMIGN suppresses MSPLIM overflow on HardFault entry" {
    var ram: fixture.Ram = .{};
    ram.putWord(test_memmap.scb.ccr, stack_pointers.ccr_stkofhfnmign);
    ram.putWord(fixture.base + 3 * 4, fixture.handler | 1);
    var cpu = try fixture.boot(&ram);
    cpu.regs.msplim = fixture.msp_top - 16;

    try std.testing.expect(!try entry.take(&cpu, 3, fixture.code));
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.xpsr & test_regs.xpsr_bits.ipsr);
    try std.testing.expectEqual(fixture.msp_top - 0x20, cpu.regs.msp);
}

test {
    _ = fp_frame;
    _ = fp_ready;
}
