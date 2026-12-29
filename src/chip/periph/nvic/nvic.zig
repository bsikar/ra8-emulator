//! The Nested Vectored Interrupt Controller: what is pending, and what taking
//! it does to the core (DDI0553 B3.19).
//!
//! Modelled host-side at the chunk boundary: stacks the caller-saved frame,
//! loads LR with EXC_RETURN, enters the handler from VTOR, and unwinds on
//! return.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const banked = @import("banked.zig");
const candidates = @import("../candidate.zig");
pub const clear = @import("clear.zig");
const clocks = @import("../clocks.zig");
const dcb = @import("../dcb.zig");
pub const debug_monitor = @import("../debug_monitor.zig");
const exc_return = @import("../exc_return.zig");
const held_reasons = @import("../held.zig");
const memmap = @import("../../core/memmap.zig");
const passed_pends = @import("../passed.zig");
const scs_mod = @import("../../core/machine/scs.zig");
const standing_pends = @import("../standing.zig");

/// Exception numbers (DDI0553 B3.6). Only the two system exceptions the
/// firmware actually pends are named; everything at or above `first_irq` is
/// an external interrupt line.
pub const pendsv: u16 = 14;
pub const systick: u16 = 15;
pub const first_irq: u16 = 16;
/// Which security state each line targets. src/chip/periph/itns.zig.
pub const itns = @import("../itns.zig");

/// Default external IRQ count (96 on RA8D2/RA8P1) and architectural ceiling (480).
pub const irq_lines: u16 = 96;
pub const irq_words: u16 = irq_lines / 32;
pub const max_irq_lines: u16 = scs_mod.max_irq_lines;
pub const max_irq_words: u16 = scs_mod.max_irq_words;

/// ICSR's pend and unpend bits for the two system exceptions.
const icsr_pendstclr: u32 = 1 << 25;
pub const icsr_pendstset: u32 = clocks.icsr_pendstset;
const icsr_pendsvclr: u32 = 1 << 27;
pub const icsr_pendsvset: u32 = 1 << 28;

/// The same four, in the shape src/chip/periph/nvic/clear.zig takes them.
pub const clear_bits = clear.Bits{
    .pendstclr = icsr_pendstclr,
    .pendstset = icsr_pendstset,
    .pendsvclr = icsr_pendsvclr,
    .pendsvset = icsr_pendsvset,
};

/// xPSR: the low nine bits are IPSR, the exception the core is executing, and
/// bit 9 records that entry pushed four bytes of padding to realign the stack.
const ipsr_mask: u32 = 0x0000_01FF;
const xpsr_stack_align: u32 = 1 << 9;

/// PRIMASK bit 0: interrupts at priority 0 and below are masked. `cpsid i`
/// sets it, and early bring-up runs under it for long stretches.
const primask_pm: u32 = 1 << 0;

/// EXC_RETURN and CONTROL live in exc_return.zig; these are the names the
/// rest of the tree already reaches for.
pub const exc_return_base: u32 = exc_return.base;
const exc_return_thread_msp: u32 = exc_return.to.thread_main;
pub const exc_return_thread_psp: u32 = exc_return.to.thread_process;
const exc_return_handler_msp: u32 = exc_return.to.handler_main;

/// The eight words entry stacks: r0-r3, r12, lr, the return address, xPSR.
pub const frame_bytes: u32 = 32;

/// Is this address an EXC_RETURN rather than somewhere to fetch from?
fn isExceptionReturn(address: u32) bool {
    return exc_return.is(address);
}

/// A pending exception and the priority it would run at. The type and the
/// comparison live in src/chip/periph/candidate.zig, where src/chip/periph/passed.zig
/// can reach them without putting the two files in an import cycle; this is
/// the name the rest of the tree already uses.
pub const Candidate = candidates.Candidate;

pub const Error = error{ NotInHandler, TooDeep, NoVector };

pub const Nvic = struct {
    /// How deep exceptions may nest before the model refuses to preempt. Real
    /// silicon is bounded by stack, not by a count; this is a guard so a
    /// runaway pend cannot walk the stack pointer off the map.
    pub const max_nesting: usize = 8;

    /// Where the vector table is when VTOR does not say. VTOR reads zero out
    /// of reset and an image that never relocates its table leaves it there,
    /// so the fallback is the base the reset vector itself came from.
    vector_base: u32 = 0,
    /// Zeroed, not undefined: a snapshot saves the whole array verbatim
    /// (RA8EMU-1183), so the slots past `depth` must hold valid candidates.
    active: [max_nesting]Candidate = @splat(.{}),
    depth: usize = 0,
    /// Exceptions entered.
    taken: u64 = 0,
    /// Handlers returned from.
    returned: u64 = 0,
    /// Pends that were ready but could not be taken: masked, outranked by the
    /// running handler, or past the nesting guard. `why` splits the same
    /// count by reason; this stays the total so the run's headline line
    /// does not move.
    held: u64 = 0,
    /// The same refusals, one counter per reason. See src/chip/periph/held.zig.
    why: held_reasons.Held = .{},
    /// Pends that lost the pick and stayed pending. `held` is about the
    /// pick's WINNER; these left no trace at all. See src/chip/periph/passed.zig.
    passed: passed_pends.Passed = .{},
    /// How long PendSV's pend bit stands before anything takes it. See
    /// src/chip/periph/standing.zig: a bit that stands for thousands of
    /// boundaries is a scheduler that never runs.
    standing: standing_pends.Standing = .{},
    /// Returns that went straight into another handler instead of back to
    /// the interrupted code. Without this the second exception waits for
    /// the next run boundary, which is thousands of instructions away.
    chained: u64 = 0,
    /// Returns that landed a thread back on the Process stack. Nonzero means
    /// a scheduler is switching threads under this run.
    thread_returns: u64 = 0,
    /// Which stack Thread mode is on, moved by exception return.
    on_process: bool = false,
    /// The Main stack as it was when the last return left it for a thread.
    main_sp: u32 = 0,
    /// Implemented external IRQ count (0..480).
    irq_lines: u16 = irq_lines,
    /// Implemented priority bits per byte (0..8).
    prio_bits: u4 = 4,
    /// Implemented SysTick timers (0..2).
    systicks: u2 = 2,

    pub fn irqWords(self: *const Nvic) u16 {
        return scs_mod.irqWordsOf(self.irq_lines);
    }

    pub fn prioMask(self: *const Nvic) u8 {
        return scs_mod.prioMaskOf(self.prio_bits);
    }

    /// The priority of the innermost active handler, or null in Thread mode.
    /// A fault no more urgent than this cannot preempt it and escalates.
    pub fn running(self: *const Nvic) ?u8 {
        return if (self.depth > 0) self.active[self.depth - 1].priority else null;
    }

    /// Fold the write-to-clear registers, then take the most urgent pend that
    /// is allowed to preempt whatever is running. Returns the exception it
    /// entered. Call it at the chunk boundary, after the clocks are charged.
    pub fn dispatch(self: *Nvic, core: anytype) !?u16 {
        try clear.registersFor(core, self.irq_lines, clear_bits);
        self.standing.boundary((try core.readWord(memmap.scb.icsr)) & icsr_pendsvset != 0);
        const candidate = (try self.pick(core, &self.passed)) orelse return null;
        if (try masked(core)) {
            self.held += 1;
            self.why.masked +%= 1;
            return null;
        }
        if (self.depth == max_nesting) {
            self.held += 1;
            self.why.deep +%= 1;
            return null;
        }
        if (self.depth > 0 and candidate.priority >= self.active[self.depth - 1].priority) {
            self.held += 1;
            self.why.outrankedBy(candidate.number, self.active[self.depth - 1].number);
            return null;
        }
        // An image with no handler for what it pended keeps the pend rather
        // than jumping to address zero, so a missing vector reads as a stuck
        // interrupt in the report instead of a fault somewhere unrelated.
        if ((try self.vectorFor(core, candidate.number)) == null) {
            self.held += 1;
            self.why.no_vector +%= 1;
            return null;
        }
        if (candidate.number == pendsv) self.standing.entered();
        try self.enter(core, candidate);
        return candidate.number;
    }

    /// Enter `exc`: stack the caller-saved frame at SP, hand the handler an
    /// EXC_RETURN in LR, and jump to its vector.
    pub fn enter(self: *Nvic, core: anytype, exc: Candidate) !void {
        if (self.depth == max_nesting) return Error.TooDeep;
        const handler = (try self.vectorFor(core, exc.number)) orelse return Error.NoVector;
        const xpsr = try core.register(.xpsr);
        // Thread mode may be running on either stack, and the frame goes on
        // the one it is using. The core banks SP on CONTROL.SPSEL, so reading
        // SP before the switch below already gives the right one.
        const from_handler = self.depth > 0;
        const on_process = !from_handler and self.on_process;

        var stacked_xpsr = xpsr & ~xpsr_stack_align;
        // The frame goes on the stack the interrupted code was running on,
        // which is the live SP either way: a thread on the Process stack is
        // running with its own pointer in SP.
        var sp = try core.register(.sp);
        // The frame is eight-byte aligned; entry pads and records the pad.
        if (sp & 4 != 0) {
            sp -= 4;
            stacked_xpsr |= xpsr_stack_align;
        }
        sp -= frame_bytes;
        try core.writeWord(sp + 0, try core.register(.r0));
        try core.writeWord(sp + 4, try core.register(.r1));
        try core.writeWord(sp + 8, try core.register(.r2));
        try core.writeWord(sp + 12, try core.register(.r3));
        try core.writeWord(sp + 16, try core.register(.r12));
        try core.writeWord(sp + 20, try core.register(.lr));
        try core.writeWord(sp + 24, try core.register(.pc));
        try core.writeWord(sp + 28, stacked_xpsr);

        // IPSR is the running exception, set before the stacks: an unprivileged
        // thread cannot write PSP, and Handler mode can (RA8EMU-294).
        try core.setRegister(.xpsr, (xpsr & ~ipsr_mask) | exc.number);
        if (on_process) {
            // The handler runs on the Main stack, so the thread's pointer is
            // left where a handler looks for it (PSP, which is what a
            // scheduler reads to find the frame it has to save) and the Main
            // stack the last return stepped off is picked back up.
            try core.setRegister(.psp, sp);
            try core.setRegister(.sp, self.main_sp);
            self.on_process = false;
        } else {
            try core.setRegister(.sp, sp);
        }
        try core.setRegister(.lr, exc_return.forEntry(from_handler, on_process));
        try core.setRegister(.pc, handler);

        self.active[self.depth] = exc;
        self.depth += 1;
        self.taken += 1;
        try clearPending(core, exc.number);
        try setActiveBit(core, exc.number, true);
    }

    /// Return from the innermost handler: restore the frame at the stack the
    /// EXC_RETURN names and resume where that frame says.
    pub fn exit(self: *Nvic, core: anytype, value: u32) !void {
        if (self.depth == 0) return Error.NotInHandler;
        const finished = self.active[self.depth - 1];
        self.depth -= 1;

        // A branch to an EXC_RETURN arrives with bit 0 already stripped, so
        // the value is matched on MODE and SPSEL and never compared whole.
        const to_process = exc_return.usesProcessStack(value);
        if (to_process) self.main_sp = try core.register(.sp);
        // A scheduler repoints PSP at the thread it picked before returning,
        // so the frame is read from PSP as it stands now, not from anything
        // entry remembered.
        var sp = if (to_process) try core.register(.psp) else try core.register(.sp);
        try core.setRegister(.r0, try core.readWord(sp + 0));
        try core.setRegister(.r1, try core.readWord(sp + 4));
        try core.setRegister(.r2, try core.readWord(sp + 8));
        try core.setRegister(.r3, try core.readWord(sp + 12));
        try core.setRegister(.r12, try core.readWord(sp + 16));
        try core.setRegister(.lr, try core.readWord(sp + 20));
        const return_address = try core.readWord(sp + 24);
        const stacked_xpsr = try core.readWord(sp + 28);
        sp += frame_bytes;
        if (stacked_xpsr & xpsr_stack_align != 0) sp += 4;

        if (exc_return.toThread(value)) self.on_process = to_process;
        if (to_process) {
            try core.setRegister(.psp, sp);
            self.thread_returns +%= 1;
        }
        try core.setRegister(.sp, sp);
        try core.setRegister(.xpsr, stacked_xpsr & ~xpsr_stack_align);
        try core.setRegister(.pc, return_address & ~@as(u32, 1));
        try setActiveBit(core, finished.number, false);
        self.returned += 1;
    }

    /// The handler address for an exception, or null when the table does not
    /// carry one (unreadable, or a zero slot, which is what an image that
    /// never wired the exception up leaves behind).
    fn vectorFor(self: *Nvic, core: anytype, number: u16) !?u32 {
        const vtor = core.readWord(memmap.scb.vtor) catch 0;
        const table = if (vtor != 0) vtor else self.vector_base;
        const handler = core.readWord(table + 4 * @as(u32, number)) catch return null;
        if (handler == 0) return null;
        return handler & ~@as(u32, 1);
    }

    /// The more urgent of the candidate standing and the one offered, with
    /// the loser counted. See src/chip/periph/passed.zig for why losing matters.
    fn consider(tally: ?*passed_pends.Passed, standing: ?Candidate, offered: Candidate) Candidate {
        const winner = candidates.better(standing, offered);
        if (tally) |keep| {
            if (candidates.loser(standing, offered, winner)) |lost| {
                keep.lost(lost.number, winner.number);
            }
        }
        return winner;
    }

    /// The most urgent pending exception that is enabled, or null. Ties go to
    /// the lower exception number, which is what the architecture does.
    /// `tally` is null for a pick that only asks whether anything is pending:
    /// a masked boundary picks twice and the losses are counted once.
    pub fn pick(self: *Nvic, core: anytype, tally: ?*passed_pends.Passed) !?Candidate {
        var best: ?Candidate = null;
        const pends = try banked.readFor(core, self.systicks);
        const quiet = dcb.masksInterrupts(try core.readWord(dcb.base));
        const prio_mask = self.prioMask();
        if (!quiet) for (pends.slice()) |pend| {
            var offered = banked.candidate(pend);
            offered.priority &= prio_mask;
            best = consider(tally, best, offered);
        };
        if (try debug_monitor.pending(core)) |monitor| {
            var offered = monitor;
            offered.priority &= prio_mask;
            best = consider(tally, best, offered);
        }
        if (!quiet) best = try self.pickIrqs(core, tally, best, prio_mask);
        if (tally) |keep| keep.boundary();
        return best;
    }

    fn pickIrqs(
        self: *const Nvic,
        core: anytype,
        tally: ?*passed_pends.Passed,
        initial: ?Candidate,
        prio_mask: u8,
    ) !?Candidate {
        var best = initial;
        const words = self.irqWords();
        var word: u16 = 0;
        while (word < words) : (word += 1) {
            const mask = scs_mod.wordIrqMaskOf(self.irq_lines, word);
            const offset = 4 * @as(u32, word);
            const enabled = (try core.readWord(memmap.nvic.iser + offset)) & mask;
            if (enabled == 0) continue;
            const ready = enabled & (try core.readWord(memmap.nvic.ispr + offset));
            if (ready == 0) continue;
            var pending = ready;
            while (pending != 0) {
                const bit: u5 = @intCast(@ctz(pending));
                pending &= pending - 1;
                const line = word * 32 + bit;
                best = consider(tally, best, .{
                    .number = first_irq + line,
                    .priority = (try irqPriority(core, line)) & prio_mask,
                });
            }
        }
        return best;
    }
};

/// NVIC_IPR is a byte per line, four to a word.
fn irqPriority(core: anytype, line: u16) !u8 {
    const word = try core.readWord(memmap.nvic.ipr + 4 * (@as(u32, line) / 4));
    return @truncate(word >> @intCast(8 * (line % 4)));
}

/// PRIMASK masks everything this model can take; NMI and HardFault ignore it
/// and neither is modelled yet. BASEPRI is not consulted for the same reason
/// the priorities barely matter yet: nothing here has two live sources.
fn masked(core: anytype) !bool {
    return (try core.register(.primask)) & primask_pm != 0;
}

pub fn clearPending(core: anytype, number: u16) !void {
    if (number == debug_monitor.number) return debug_monitor.clear(core);
    if (number == systick or number == pendsv) {
        const bit: u32 = if (number == systick) icsr_pendstset else icsr_pendsvset;
        const icsr = try core.readWord(memmap.scb.icsr);
        try core.writeWord(memmap.scb.icsr, icsr & ~bit);
        return;
    }
    // A system exception below the first IRQ has no NVIC pending bit at all:
    // SysTick and PendSV keep theirs in ICSR (above), and the rest, MemManage
    // among them, are pended by the fault itself and have nothing to clear.
    if (number < first_irq) return;
    const line = number - first_irq;
    const address = memmap.nvic.ispr + 4 * (@as(u32, line) / 32);
    const mask = @as(u32, 1) << @intCast(line % 32);
    try core.writeWord(address, (try core.readWord(address)) & ~mask);
}

/// NVIC_IABR: what a handler reads to ask whether a line is running.
pub fn setActiveBit(core: anytype, number: u16, active: bool) !void {
    if (number == debug_monitor.number) return debug_monitor.setActive(core, active);
    if (number < first_irq) return;
    const line = number - first_irq;
    const address = memmap.nvic.iabr + 4 * (@as(u32, line) / 32);
    const mask = @as(u32, 1) << @intCast(line % 32);
    const current = try core.readWord(address);
    try core.writeWord(address, if (active) current | mask else current & ~mask);
}

test "a pended SysTick is entered with a stacked frame and an EXC_RETURN" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.setRegister(.pc, 0x2200_0400);
    try core.setRegister(.r0, 0xAAAA_AAAA);
    try core.setRegister(.lr, 0x2200_0500);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, test_systick), try irqs.dispatch(&core));
    try std.testing.expectEqual(FakeCore.handlerFor(test_systick), try core.register(.pc));
    try std.testing.expectEqual(test_exc_return_thread_msp, try core.register(.lr));
    try std.testing.expectEqual(@as(u32, test_systick), (try core.register(.xpsr)) & test_ipsr_mask);
    try std.testing.expectEqual(@as(u32, 0x2200_8000 - test_frame_bytes), try core.register(.sp));
    try std.testing.expectEqual(@as(u32, 0xAAAA_AAAA), try core.readWord(0x2200_8000 - test_frame_bytes));
    try std.testing.expectEqual(@as(u32, 0x2200_0400), try core.readWord(0x2200_8000 - 8));
    // Taking it consumed the pend: it is not taken twice.
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));
}

test "returning restores the frame and lands back where the exception hit" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.setRegister(.pc, 0x2200_0400);
    try core.setRegister(.r2, 0x1234_5678);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);

    var irqs = test_Nvic{};
    _ = try irqs.dispatch(&core);
    // The handler clobbers what it is allowed to clobber.
    try core.setRegister(.r2, 0);
    try core.setRegister(.pc, test_exc_return_thread_msp);
    try irqs.exit(&core, test_exc_return_thread_msp);

    try std.testing.expectEqual(@as(u32, 0x2200_0400), try core.register(.pc));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try core.register(.r2));
    try std.testing.expectEqual(@as(u32, 0x2200_8000), try core.register(.sp));
    try std.testing.expectEqual(@as(u32, 0), (try core.register(.xpsr)) & test_ipsr_mask);
    try std.testing.expectEqual(@as(u64, 1), irqs.returned);
    try std.testing.expectEqual(@as(usize, 0), irqs.depth);
}

test "an unaligned stack pointer is padded and the pad is given back" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_7FFC);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);

    var irqs = test_Nvic{};
    _ = try irqs.dispatch(&core);
    try std.testing.expectEqual(@as(u32, 0x2200_7FF8 - test_frame_bytes), try core.register(.sp));
    try std.testing.expect(try core.readWord(0x2200_7FF8 - 4) & test_xpsr_stack_align != 0);

    try core.setRegister(.pc, test_exc_return_thread_msp);
    try irqs.exit(&core, test_exc_return_thread_msp);
    try std.testing.expectEqual(@as(u32, 0x2200_7FFC), try core.register(.sp));
}

test "cpsid i holds a pend instead of losing it" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.setRegister(.primask, test_primask_pm);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));
    try std.testing.expectEqual(@as(u64, 1), irqs.held);

    // cpsie i, and the exception that was waiting is taken.
    try core.setRegister(.primask, 0);
    try std.testing.expectEqual(@as(?u16, test_systick), try irqs.dispatch(&core));
}

test "an enabled line is taken, a disabled one is not" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    // Line 5 pending but not enabled.
    try core.writeWord(test_memmap.nvic.ispr, 1 << 5);

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));

    try core.writeWord(test_memmap.nvic.iser, 1 << 5);
    try std.testing.expectEqual(@as(?u16, test_first_irq + 5), try irqs.dispatch(&core));
    try std.testing.expect(try core.readWord(test_memmap.nvic.iabr) & (1 << 5) != 0);
    try core.setRegister(.pc, test_exc_return_thread_msp);
    try irqs.exit(&core, test_exc_return_thread_msp);
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(test_memmap.nvic.iabr));
}

test "a write to ICER disables the line it names" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.writeWord(test_memmap.nvic.iser, (1 << 5) | (1 << 9));
    try core.writeWord(test_memmap.nvic.ispr, 1 << 5);
    try core.writeWord(test_memmap.nvic.icer, 1 << 5);

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));
    try std.testing.expectEqual(@as(u32, 1 << 9), try core.readWord(test_memmap.nvic.iser));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(test_memmap.nvic.icer));
}

test "ICSR's clear bit unpends SysTick before it is ever entered" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset | test_icsr_pendstclr);

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));
    try std.testing.expectEqual(@as(u32, 0), try core.readWord(test_memmap.scb.icsr));
}

test "the more urgent line wins, and ties go to the lower exception number" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.writeWord(test_memmap.nvic.iser, (1 << 2) | (1 << 3));
    try core.writeWord(test_memmap.nvic.ispr, (1 << 2) | (1 << 3));
    // IPR byte per line: line 2 at 0x80, line 3 at 0x20 (more urgent).
    try core.writeWord(test_memmap.nvic.ipr, (0x80 << 16) | (0x20 << 24));

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, test_first_irq + 3), try irqs.dispatch(&core));
    try core.setRegister(.pc, test_exc_return_thread_msp);
    try irqs.exit(&core, test_exc_return_thread_msp);
    try std.testing.expectEqual(@as(?u16, test_first_irq + 2), try irqs.dispatch(&core));

    // Same priority now, so the lower number goes first.
    try core.setRegister(.pc, test_exc_return_thread_msp);
    try irqs.exit(&core, test_exc_return_thread_msp);
    try core.writeWord(test_memmap.nvic.ipr, 0);
    try core.writeWord(test_memmap.nvic.ispr, (1 << 2) | (1 << 3));
    try std.testing.expectEqual(@as(?u16, test_first_irq + 2), try irqs.dispatch(&core));
}

test "a running handler is only preempted by something more urgent" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.writeWord(test_memmap.nvic.iser, (1 << 2) | (1 << 3));
    try core.writeWord(test_memmap.nvic.ispr, 1 << 2);
    try core.writeWord(test_memmap.nvic.ipr, (0x40 << 16) | (0x40 << 24));

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, test_first_irq + 2), try irqs.dispatch(&core));

    // Equal priority does not preempt.
    try core.writeWord(test_memmap.nvic.ispr, 1 << 3);
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));
    try std.testing.expectEqual(@as(u64, 1), irqs.held);

    // More urgent does, and nests: LR says the return is into a handler.
    try core.writeWord(test_memmap.nvic.ipr, (0x40 << 16) | (0x10 << 24));
    try std.testing.expectEqual(@as(?u16, test_first_irq + 3), try irqs.dispatch(&core));
    try std.testing.expectEqual(test_exc_return_handler_msp, try core.register(.lr));
    try std.testing.expectEqual(@as(usize, 2), irqs.depth);
}

test "EXC_RETURN is recognised and ordinary addresses are not" {
    try std.testing.expect(test_isExceptionReturn(test_exc_return_thread_msp));
    try std.testing.expect(test_isExceptionReturn(test_exc_return_handler_msp));
    try std.testing.expect(!test_isExceptionReturn(0x2200_0400));
    try std.testing.expect(!test_isExceptionReturn(test_memmap.ppb_base));
}

test "returning with nothing active is an error, not a silent unwind" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var irqs = test_Nvic{};
    try std.testing.expectError(test_Error.NotInHandler, irqs.exit(&core, test_exc_return_thread_msp));
}

test "a pend with no handler in the table is held, not jumped to" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.setRegister(.sp, 0x2200_8000);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);

    // No VTOR, no fallback base, so nothing to enter.
    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));
    try std.testing.expectEqual(@as(u64, 1), irqs.held);
    try std.testing.expect(try core.readWord(test_memmap.scb.icsr) & test_icsr_pendstset != 0);
}

test "with VTOR still zero the reset vector base is where the table is" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    // The image never relocated the table: VTOR reads as it resets.
    try core.writeWord(test_memmap.scb.vtor, 0);
    try core.setRegister(.sp, 0x2200_8000);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);

    var irqs = test_Nvic{ .vector_base = 0x2200_0000 };
    try std.testing.expectEqual(@as(?u16, test_systick), try irqs.dispatch(&core));
    try std.testing.expectEqual(FakeCore.handlerFor(test_systick), try core.register(.pc));
}

test "running is null in Thread mode and the innermost handler's priority inside one" {
    var unit = test_Nvic{};
    try std.testing.expect(unit.running() == null);
    unit.active[0] = .{ .number = 16, .priority = 0x80 };
    unit.active[1] = .{ .number = 17, .priority = 0x40 };
    unit.depth = 2;
    try std.testing.expectEqual(@as(?u8, 0x40), unit.running());
    unit.depth = 1;
    try std.testing.expectEqual(@as(?u8, 0x80), unit.running());
}

test "DHCSR.C_MASKINTS holds SysTick and external lines back while debug is on" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2200_8000);
    try core.writeWord(test_memmap.nvic.ispr, 1 << 5);
    try core.writeWord(test_memmap.nvic.iser, 1 << 5);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);
    const dhcsr = chip_root.periph.dcb;
    try core.writeWord(dhcsr.base, dhcsr.dhcsr_bits.c_debugen | dhcsr.dhcsr_bits.c_maskints);

    var irqs = test_Nvic{};
    try std.testing.expectEqual(@as(?u16, null), try irqs.dispatch(&core));
    try core.writeWord(dhcsr.base, dhcsr.dhcsr_bits.c_debugen);
    try std.testing.expectEqual(@as(?u16, test_systick), try irqs.dispatch(&core));
}

test "an unprivileged thread on the Process stack has its frame left in PSP" {
    var core = FakeCore{ .words = std.AutoHashMap(u32, u32).init(std.testing.allocator), .unprivileged = true };
    defer core.deinit();
    try core.plantVectorTable();
    try core.setRegister(.sp, 0x2219_0CF0);
    try core.setRegister(.pc, 0x020C_1442);
    try core.writeWord(test_memmap.scb.icsr, test_icsr_pendstset);

    var irqs = test_Nvic{ .on_process = true, .main_sp = 0x2219_FFE0 };
    try std.testing.expectEqual(@as(?u16, test_systick), try irqs.dispatch(&core));
    // A module thread's SVC handler reads its frame through PSP; a dropped
    // write left it on whatever the last switch-in had put there.
    const frame = 0x2219_0CF0 - test_frame_bytes;
    try std.testing.expectEqual(@as(u32, frame), try core.register(.psp));
    try std.testing.expectEqual(@as(u32, 0x020C_1442), try core.readWord(frame + 24));
    try std.testing.expectEqual(@as(u32, 0x2219_FFE0), try core.register(.sp));
}

test "pickIrqs ctz scan preserves priority preemption and lower-IRQ tie-breaking" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    const bits: u32 = (@as(u32, 1) << 0) | (@as(u32, 1) << 15) | (@as(u32, 1) << 31);
    try core.writeWord(test_memmap.nvic.iser, bits);
    try core.writeWord(test_memmap.nvic.ispr, bits);
    // All three at priority 0x40: lowest exception number (IRQ 0 -> exc 16) wins.
    try core.writeWord(test_memmap.nvic.ipr + 0, 0x0000_0040);
    try core.writeWord(test_memmap.nvic.ipr + 12, 0x4000_0000);
    try core.writeWord(test_memmap.nvic.ipr + 28, 0x4000_0000);

    var irqs = test_Nvic{};
    var tally = passed_pends.Passed{};
    const tied = (try irqs.pick(&core, &tally)).?;
    try std.testing.expectEqual(@as(u16, test_first_irq + 0), tied.number);
    try std.testing.expectEqual(@as(u8, 0x40), tied.priority);
    try std.testing.expectEqual(@as(u64, 2), tally.losses);
    try std.testing.expectEqual(@as(u16, test_first_irq + 15), tally.loser);
    try std.testing.expectEqual(@as(u16, test_first_irq + 0), tally.winner);

    // Raise IRQ 31 to higher urgency (0x20): bit 31 now wins over bits 0 and 15.
    try core.writeWord(test_memmap.nvic.ipr + 28, 0x2000_0000);
    const urgent = (try irqs.pick(&core, null)).?;
    try std.testing.expectEqual(@as(u16, test_first_irq + 31), urgent.number);
    try std.testing.expectEqual(@as(u8, 0x20), urgent.priority);
}

test {
    _ = banked;
    _ = clear;
    _ = debug_monitor;
    _ = itns;
}

const test_memmap = chip_root.core.memmap;

const mod = @This();

const test_Error = mod.Error;

const test_Nvic = mod.Nvic;

const test_exc_return_handler_msp = mod.exc_return_handler_msp;

const test_exc_return_thread_msp = mod.exc_return_thread_msp;

const test_first_irq = mod.first_irq;

const test_frame_bytes = mod.frame_bytes;

const test_icsr_pendstclr = mod.icsr_pendstclr;

const test_icsr_pendstset = mod.icsr_pendstset;

const test_ipsr_mask = mod.ipsr_mask;

const test_isExceptionReturn = mod.isExceptionReturn;

const test_primask_pm = mod.primask_pm;

const test_systick = mod.systick;

const test_xpsr_stack_align = mod.xpsr_stack_align;

/// A core-shaped stand-in: PPB words in a map, registers in an array, so the
/// controller can be tested without a CPU underneath it.
const FakeCore = struct {
    const Name = enum { pc, sp, lr, r0, r1, r2, r3, r12, xpsr, primask, psp };

    words: std.AutoHashMap(u32, u32),
    registers: std.EnumArray(Name, u32) = std.EnumArray(Name, u32).initFill(0),
    /// The rule for an unprivileged thread: a PSP write from Thread
    /// mode is dropped, so only one made from Handler mode lands.
    unprivileged: bool = false,

    fn init(allocator: std.mem.Allocator) FakeCore {
        return .{ .words = std.AutoHashMap(u32, u32).init(allocator) };
    }

    fn deinit(self: *FakeCore) void {
        self.words.deinit();
    }

    pub fn readWord(self: *FakeCore, address: u32) !u32 {
        return self.words.get(address) orelse 0;
    }

    pub fn writeWord(self: *FakeCore, address: u32, value: u32) !void {
        try self.words.put(address, value);
    }

    pub fn register(self: *FakeCore, which: Name) !u32 {
        return self.registers.get(which);
    }

    pub fn setRegister(self: *FakeCore, which: Name, value: u32) !void {
        const thread = self.registers.get(.xpsr) & test_ipsr_mask == 0;
        if (which == .psp and self.unprivileged and thread) return;
        self.registers.set(which, value);
    }

    /// A vector table at 0x22000000 whose every handler is `base + 0x100 * n`.
    fn plantVectorTable(self: *FakeCore) !void {
        try self.writeWord(test_memmap.scb.vtor, 0x2200_0000);
        var number: u32 = 0;
        while (number < 48) : (number += 1) {
            try self.writeWord(0x2200_0000 + 4 * number, 0x2200_1000 + 0x100 * number + 1);
        }
    }

    fn handlerFor(number: u32) u32 {
        return 0x2200_1000 + 0x100 * number;
    }
};
