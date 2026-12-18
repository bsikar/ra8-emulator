//! Whether a stretch of execution can change anything at all.
//!
//! WHY THIS EXISTS. The suite drives this emulator with windows measured in
//! seconds, and the model charges one cycle per instruction, so a modelled
//! second costs as many instructions as the firmware's clock has hertz.
//! `k_ra8_cpuclk0_hz` is a gigahertz, so a four second probe window on an
//! image that finishes CGC bring-up is four billion instructions. Measured
//! on this corpus: `threadx_blink` spends 519 seconds of wall time and does
//! not reach its window, while `blink`, which never leaves the source it
//! resets on, passes its own in two. The split is not slow images against
//! fast ones; it is images that brought the PLL up against images that did
//! not, and it is two and a half orders of magnitude.
//!
//! Almost all of that budget goes into a spin. ThreadX idles in
//! `__tx_ts_wait`, six instructions that reload `_tx_thread_execute_ptr`,
//! store it over `_tx_thread_current_ptr` and branch back. Nothing in the
//! loop can make it exit. Only the SysTick handler can, and in this model a
//! handler runs at a chunk boundary, so every instruction between two
//! boundaries is known in advance to be wasted. There is no WFI to key on:
//! the loop is an ordinary branch, which is why nothing accelerates it today.
//!
//! WHAT IS PROVED, not guessed. A stretch is skipped only after the machine
//! has been stepped back to a state IDENTICAL to the one it started in: the
//! whole general register file, both stack pointers, the flags, and every
//! word that masks interrupts. A loop that returns to its own first
//! instruction with all of that unchanged will do so again, forever, until
//! something outside it intervenes. The skipped instructions are still
//! CHARGED to the clocks, so modelled time is untouched and the interrupt
//! that ends the spin arrives exactly when it would have: what is dropped is
//! the executing, never the time.
//!
//! MEMORY IS THE HOLE A REGISTER COMPARISON LEAVES, and it is not
//! hypothetical: `__tx_ts_wait` stores on every pass. A loop can restore
//! every register and still walk a counter in RAM, and on this corpus that
//! counter is frequently the very symbol the probe contract reads. So a
//! store during the probe disturbs the seam unless the model can see it
//! changed nothing: a store into ordinary RAM that writes back the value
//! already there is harmless, and a store anywhere else is not, because a
//! peripheral register can act on a write whose read-back never moves.
//!
//! `core` is taken as `anytype`: it keeps this file off the engine's
//! import cycle, and nothing here touches C.
const std = @import("std");

const fault = @import("fault.zig");
const memmap = @import("memmap.zig");

const chip_root = @import("../root.zig");

pub const limits = struct {
    /// Instructions a closure probe may step before giving up. Small on
    /// purpose: a stretch that is NOT idle pays this many single steps at
    /// every boundary, and an idle loop is a handful of instructions wide.
    /// ThreadX's is six and the widest this corpus shows is under twenty.
    pub const probe: usize = 64;
    /// Words in a snapshot: r0 through r12, both stack pointers and the
    /// one in use, the link register, the program counter, the flags, and
    /// the four words that mask or select interrupts.
    pub const watched: usize = 23;
};

/// The registers a closed loop has to come back to, in the order a
/// snapshot fills them.
const order = .{
    .r0,  .r1,  .r2,   .r3,      .r4,        .r5,      .r6,
    .r7,  .r8,  .r9,   .r10,     .r11,       .r12,     .sp,
    .lr,  .pc,  .xpsr, .primask, .faultmask, .basepri, .control,
    .msp, .psp,
};

/// One reading of the whole architectural state.
pub const State = struct {
    regs: [limits.watched]u32 = @splat(0),

    pub fn same(self: State, other: State) bool {
        return std.mem.eql(u32, &self.regs, &other.regs);
    }
};

/// Read the machine. Twenty-three register reads, which is nothing beside
/// the tens of thousands of instructions a boundary otherwise carries.
pub fn snapshot(core: anytype) !State {
    var out = State{};
    inline for (order, 0..) |which, index| {
        out.regs[index] = try core.register(which);
    }
    return out;
}

/// What a probe found.
pub const Look = struct {
    /// Instructions actually stepped, which the caller still owes the
    /// clocks whether or not the loop closed.
    ran: usize = 0,
    /// The machine came back to the state it started in and nothing it did
    /// on the way can be seen from outside it.
    closed: bool = false,
    /// A step faulted. The probe stops there and the caller handles it the
    /// way it handles a fault in any other stretch.
    fault: ?fault.Fault = null,
};

/// Does a store at this address land in ordinary RAM, where writing back
/// the value already there changes nothing?
///
/// The PPB is deliberately NOT ordinary here even though the board maps it
/// as RAM: SysTick, the NVIC and the SCB answer on it, and several of their
/// registers act on a write whose read-back does not move.
fn plainMemory(address: u64, size: u32) bool {
    if (address > std.math.maxInt(u32)) return false;
    const base: u32 = @truncate(address);
    if (base >= 0xE000_0000) return false;
    return memmap.coversRam(base, size);
}

/// The seam itself: what it has proved, and what it saved.
pub const Seam = struct {
    /// Raised only for the length of a probe, so the write hook costs a
    /// compare and a return everywhere else.
    armed: bool = false,
    /// Set by the hook when a store during a probe did something the model
    /// cannot show was harmless.
    disturbed: bool = false,
    /// The state the machine was last proved idle in. Held so a run that
    /// stays idle across many boundaries pays one snapshot each rather
    /// than a fresh probe.
    known: ?State = null,
    /// Loops proved closed.
    closures: u64 = 0,
    /// Boundaries whose stretch was charged without being executed.
    boundaries: u64 = 0,
    /// Instructions charged to the clocks and never executed.
    skipped: u64 = 0,

    /// Called by the hook. Anything it cannot show harmless lands here.
    pub fn disturb(self: *Seam) void {
        self.disturbed = true;
    }

    /// Is the machine still in the state a probe already proved closed?
    /// One snapshot, no stepping: this is the case that carries a long
    /// idle stretch, so it has to be the cheap one.
    pub fn resting(self: *Seam, core: anytype) !bool {
        const held = self.known orelse return false;
        const now = try snapshot(core);
        if (now.same(held)) return true;
        self.known = null;
        return false;
    }

    /// Step the head of a stretch looking for a loop that closes on itself.
    ///
    /// Single steps rather than one bounded run, because the answer needed
    /// is "did the machine return to this exact state", and a run of a
    /// fixed count lands wherever the loop's length leaves it. A loop of
    /// length L closes within L steps, so the budget bounds the loop width
    /// this can see rather than the work it does on an idle machine.
    ///
    /// A DISTURBED PROBE STOPS STEPPING AT ONCE rather than running its
    /// budget out. Once a store the model cannot show was harmless has
    /// happened, no later step can prove anything: the answer is already
    /// "not closed", and every further step is work done for a result that
    /// cannot change. Checking it only where the loop closes, which is what
    /// this did, means a probe that never closes steps the whole budget
    /// anyway.
    ///
    /// That is not merely wasted work, and the reason is the single step.
    /// A hook that wants to END the stretch stops the emulator by asking
    /// the run to stop, and inside a one-instruction run that request buys
    /// nothing: the run was ending after that instruction regardless, and
    /// the loop here simply steps again. So a hook could ask 64 times and
    /// be overridden 64 times. Measured on `threadx_blink` with the old
    /// `--drain-pends` flag: 639936 pend stops asked for and 10002 honoured,
    /// and 639936 is exactly 64 (this budget) times the 9999 stretches
    /// that carried any. The stop a hook asks for during a probe is now
    /// the end of the probe.
    pub fn look(self: *Seam, core: anytype, pc: u32, budget: usize) !Look {
        const opening = try snapshot(core);
        self.disturbed = false;
        self.armed = true;
        defer self.armed = false;
        var ran: usize = 0;
        var at = pc;
        while (ran < budget) {
            if (try core.runChunk(at, 1, null)) |taken| {
                return .{ .ran = ran, .fault = taken };
            }
            ran += 1;
            const now = try snapshot(core);
            if (now.same(opening)) {
                if (self.disturbed) return .{ .ran = ran };
                self.closures += 1;
                self.known = opening;
                return .{ .ran = ran, .closed = true };
            }
            if (self.disturbed) return .{ .ran = ran };
            at = try core.register(.pc);
        }
        return .{ .ran = ran };
    }

    /// Forget a proof an outside event has just invalidated.
    ///
    /// `resting` compares registers, and that is the whole proof only while
    /// nothing outside the loop writes the memory the loop READS. An
    /// exception handler breaks both halves of that at once: it can store
    /// the very word the spin is waiting on, and it returns leaving the
    /// spin's registers exactly as it found them, so the snapshot still
    /// matches a state that has stopped being idle. The header above says
    /// the proof holds until something outside intervenes; this is how the
    /// seam is told that it did.
    ///
    /// Measured on `threadx_blink`, where `__tx_ts_wait` waits on
    /// `_tx_thread_execute_ptr` and a handler is the only thing that ever
    /// sets it: without this the seam went on skipping the loop after the
    /// word went non-zero, and the image never ran a thread again.
    ///
    /// NOT COVERED, deliberately: a peripheral that writes RAM on its own,
    /// a DMA transfer landing in a buffer a spin polls, is the same shape
    /// and is not stirred here. The boundary's peripheral blocks run every
    /// time round, so treating them as intervention would retire the seam
    /// altogether, and no image in this corpus waits on one.
    pub fn stir(self: *Seam) void {
        self.known = null;
    }

    /// Charge a stretch nobody has to execute.
    pub fn skip(self: *Seam, instructions: usize) void {
        if (instructions == 0) return;
        self.boundaries += 1;
        self.skipped += instructions;
    }
};

const idle = @This();

const test_fault = chip_root.core.fault;

/// A core that hands out scripted register states, one per step. Enough of
/// the engine's surface for the seam: a register read, a one-instruction
/// run, and nothing else.
const Fake = struct {
    /// One entry per step, each the value every watched register takes at
    /// that step. A loop is written as a list that returns to its first
    /// entry.
    script: []const u32,
    at: usize = 0,
    /// Stores the fake makes on the way, handed to the seam the way the
    /// write hook would.
    disturbs: []const usize = &.{},
    seam: ?*idle.Seam = null,
    steps: usize = 0,

    pub fn register(self: *Fake, which: anytype) !u32 {
        _ = which;
        return self.script[self.at % self.script.len];
    }

    pub fn runChunk(self: *Fake, start: u32, instructions: usize, watch: ?*test_fault.Watch) !?test_fault.Fault {
        _ = start;
        _ = watch;
        self.steps += instructions;
        for (self.disturbs) |when| {
            if (when == self.at) if (self.seam) |s| s.disturb();
        }
        self.at += instructions;
        return null;
    }
};

test "a loop that comes back to its opening state closes" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam };
    const looked = try seam.look(&core, 0, idle.limits.probe);
    try std.testing.expect(looked.closed);
    try std.testing.expectEqual(@as(usize, 3), looked.ran);
    try std.testing.expectEqual(@as(u64, 1), seam.closures);
}

test "a machine that keeps moving does not close" {
    var seam = idle.Seam{};
    var walking = @as([idle.limits.probe + 8]u32, @splat(0));
    for (&walking, 0..) |*slot, index| {
        slot.* = @intCast(index + 1);
    }
    var core = Fake{ .script = &walking, .seam = &seam };
    const looked = try seam.look(&core, 0, idle.limits.probe);
    try std.testing.expect(!looked.closed);
    try std.testing.expectEqual(idle.limits.probe, looked.ran);
    try std.testing.expectEqual(@as(u64, 0), seam.closures);
}

test "a store the model cannot show harmless refuses the closure" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam, .disturbs = &.{1} };
    const looked = try seam.look(&core, 0, idle.limits.probe);
    try std.testing.expect(!looked.closed);
    // Two, not the three it takes to come back round: the probe stops on
    // the disturbing step rather than finishing a loop whose answer is
    // already settled. The steps it did take are still owed to the clocks.
    try std.testing.expectEqual(@as(usize, 2), looked.ran);
    try std.testing.expectEqual(@as(u64, 0), seam.closures);
}

test "a disturbed probe stops stepping instead of running its budget out" {
    var seam = idle.Seam{};
    var walking = @as([idle.limits.probe + 8]u32, @splat(0));
    for (&walking, 0..) |*slot, index| {
        slot.* = @intCast(index + 1);
    }
    var core = Fake{ .script = &walking, .seam = &seam, .disturbs = &.{2} };
    const looked = try seam.look(&core, 0, idle.limits.probe);
    try std.testing.expect(!looked.closed);
    // Without the early exit this walks the whole budget, because the
    // state never returns to its opening and the disturbance is only
    // consulted where a loop closes.
    try std.testing.expectEqual(@as(usize, 3), looked.ran);
    try std.testing.expectEqual(@as(usize, 3), core.steps);
}

test "an undisturbed probe still walks the whole budget" {
    var seam = idle.Seam{};
    var walking = @as([idle.limits.probe + 8]u32, @splat(0));
    for (&walking, 0..) |*slot, index| {
        slot.* = @intCast(index + 1);
    }
    var core = Fake{ .script = &walking, .seam = &seam };
    const looked = try seam.look(&core, 0, idle.limits.probe);
    try std.testing.expectEqual(idle.limits.probe, looked.ran);
}

test "a loop wider than the probe budget is not seen" {
    var seam = idle.Seam{};
    var wide = @as([idle.limits.probe + 4]u32, @splat(0));
    for (&wide, 0..) |*slot, index| {
        slot.* = @intCast(index + 1);
    }
    var core = Fake{ .script = &wide, .seam = &seam };
    const looked = try seam.look(&core, 0, idle.limits.probe);
    try std.testing.expect(!looked.closed);
}

test "a machine proved idle is recognised again without stepping" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam };
    _ = try seam.look(&core, 0, idle.limits.probe);
    const before = core.steps;
    try std.testing.expect(try seam.resting(&core));
    try std.testing.expectEqual(before, core.steps);
}

test "a machine that moved on is no longer resting" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam };
    _ = try seam.look(&core, 0, idle.limits.probe);
    core.at = 1;
    try std.testing.expect(!try seam.resting(&core));
    // And the stale proof is dropped rather than held against a later step.
    try std.testing.expect(seam.known == null);
}

test "nothing is resting before anything has been proved" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{42}, .seam = &seam };
    try std.testing.expect(!try seam.resting(&core));
}

test "a skipped stretch is counted, an empty one is not" {
    var seam = idle.Seam{};
    seam.skip(0);
    try std.testing.expectEqual(@as(u64, 0), seam.boundaries);
    seam.skip(50_000);
    seam.skip(50_000);
    try std.testing.expectEqual(@as(u64, 2), seam.boundaries);
    try std.testing.expectEqual(@as(u64, 100_000), seam.skipped);
}

test "ordinary RAM is where a value-for-value store proves nothing changed" {
    try std.testing.expect(idle.plainMemory(0x2200_0000, 4));
    try std.testing.expect(idle.plainMemory(0x2000_0000, 1));
    try std.testing.expect(idle.plainMemory(0x6800_0000, 4));
}

test "the private peripheral bus is not ordinary memory" {
    // Mapped as RAM by the board, but SysTick, the NVIC and the SCB answer
    // on it and act on writes their own read-back does not show.
    try std.testing.expect(!idle.plainMemory(0xE000_E010, 4));
    try std.testing.expect(!idle.plainMemory(0xE000_ED04, 4));
}

test "a peripheral register is not ordinary memory either" {
    try std.testing.expect(!idle.plainMemory(0x4000_0000, 4));
    try std.testing.expect(!idle.plainMemory(0x1_0000_0000, 4));
}

test "a proved seam rests where it stands" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam };
    try std.testing.expect((try seam.look(&core, 0, idle.limits.probe)).closed);
    // Back at the head of the loop, so the cheap path answers without
    // stepping anything.
    try std.testing.expect(try seam.resting(&core));
    try std.testing.expectEqual(@as(usize, 3), core.steps);
}

test "a stirred seam will not rest on a proof an interrupt invalidated" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam };
    try std.testing.expect((try seam.look(&core, 0, idle.limits.probe)).closed);
    try std.testing.expect(try seam.resting(&core));
    // A handler ran. The registers it left behind are identical, which is
    // exactly why the seam cannot be allowed to trust them: the word the
    // loop waits on lives in memory the snapshot never saw.
    seam.stir();
    try std.testing.expect(!(try seam.resting(&core)));
}

test "stirring a seam that proved nothing is harmless" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam };
    seam.stir();
    try std.testing.expect(!(try seam.resting(&core)));
    // And the seam still works afterwards.
    try std.testing.expect((try seam.look(&core, 0, idle.limits.probe)).closed);
}

test "a stir does not discard what the seam has already saved" {
    var seam = idle.Seam{};
    var core = Fake{ .script = &.{ 10, 20, 30 }, .seam = &seam };
    try std.testing.expect((try seam.look(&core, 0, idle.limits.probe)).closed);
    seam.skip(500);
    seam.stir();
    try std.testing.expectEqual(@as(u64, 1), seam.closures);
    try std.testing.expectEqual(@as(u64, 1), seam.boundaries);
    try std.testing.expectEqual(@as(u64, 500), seam.skipped);
}
