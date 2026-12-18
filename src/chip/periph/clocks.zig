//! The modelled time bases: the DWT cycle counter and SysTick.
//!
//! The core stops at instruction boundaries and has no clock of its own, so
//! nothing inside the PPB moves on its own. The firmware does not care that a
//! clock is missing until it waits on one: `ra8_delay_ms` spins on DWT_CYCCNT
//! whenever interrupts are masked (which is the whole of early bring-up, since
//! SystemInit runs `cpsid i`), and a bare-metal delay spins on SysTick's
//! COUNTFLAG. Against a plain-RAM PPB both reads answer the same value forever
//! and the run burns its whole budget in one loop.
//!
//! So the run loop is chunked, and one chunk of execution is charged as one
//! chunk of time: the C emulator on dev charges DWT_CYCCNT
//! `k_dwt_cyccnt_per_chunk` (500000, the same number as its chunk budget) per
//! outer chunk and arms one SysTick period in the same place. This is that
//! cadence, with SysTick counted down properly rather than armed.

const std = @import("std");

const cadence = @import("../core/cadence.zig");
const memmap = @import("../core/memmap.zig");

const chip_root = @import("../root.zig");

pub const event_queue = @import("time/event_queue.zig");

/// When each core's SysTick next wraps (RA8EMU-515).
pub const systick_due = @import("time/systick_due.zig");

/// The machine's virtual time and its event queue (RA8EMU-179).
pub const timebase = @import("time/timebase.zig");

/// The machine's clock and what is scheduled on it, as the board holds them.
pub const Time = struct {
    base: timebase.TimeBase = .{},
    queue: event_queue.EventQueue = .{},
};

/// The SDRAM controller and the SDCLK output control: sdramc.zig.
pub const sdram = @import("sdramc.zig");

/// Instructions per outer chunk, and the cycles charged for one (~1 IPC on
/// the M85). The width itself is the run's cadence (src/chip/core/cadence.zig):
/// dev's 500000 was one number for both, and splitting them is what let the
/// boundary get fine enough for a bounded poll loop to see a counter move.
pub const chunk_instructions: u32 = cadence.instructions;

/// SYST_CSR bits.
pub const csr_enable: u32 = 1 << 0;
pub const csr_tickint: u32 = 1 << 1;
pub const csr_countflag: u32 = 1 << 16;

/// The SysTick counter and its reload are 24-bit.
pub const counter_mask: u32 = 0x00FF_FFFF;

/// ICSR.PENDSTSET: the SysTick exception is pended.
pub const icsr_pendstset: u32 = 1 << 26;

/// DWT_CTRL.CYCCNTENA and DEMCR.TRCENA, the two enables CYCCNT counts behind.
const dwt_ctrl_cyccntena: u32 = 1 << 0;
pub const demcr_trcena: u32 = 1 << 24;

/// The words one SysTick timer lives at, and the ICSR its wrap pends into.
/// The default is the timer the normal window names (memmap.syst); a core's
/// Non-secure timer is the same logic run against `non_secure` (RA8EMU-154).
pub const Words = struct {
    csr: u32 = memmap.syst.csr,
    rvr: u32 = memmap.syst.rvr,
    cvr: u32 = memmap.syst.cvr,
    icsr: u32 = memmap.scb.icsr,
    present: bool = true,

    /// An unimplemented SysTick instance (`systicks == 0` or absent NS bank).
    pub const absent = Words{ .present = false };

    /// The Non-secure timer at the SCS alias, 0xE002_E010 (DDI0553 B6.2).
    /// Its pend word is left to the caller that wires it.
    pub const non_secure = Words{
        .csr = memmap.syst.csr + alias_offset,
        .rvr = memmap.syst.rvr + alias_offset,
        .cvr = memmap.syst.cvr + alias_offset,
    };
};

/// How far the SCS Non-secure alias sits above the normal window.
const alias_offset: u32 = 0x0002_0000;

/// The time bases, advanced once per chunk by whoever runs the core.
///
/// The counters here are telemetry, not architectural state: the registers the
/// firmware reads are the PPB words themselves, which is why every field below
/// is a count of what this model did rather than a shadow of a register.
pub const Clocks = struct {
    /// Instructions in a normal run boundary. A field rather than a constant
    /// so a test can run a short chunk; the default is the C tree's chunk.
    per_chunk: u32 = chunk_instructions,
    /// Which SysTick timer this base counts down.
    words: Words = .{},
    /// Modelled core cycles this run covered. Unconditional, because time
    /// passes whether or not the firmware is watching it: this
    /// is the run's own account of how far it got, and it is the only field
    /// here that every image has.
    elapsed: u64 = 0,
    /// Of those, the ones handed to DWT_CYCCNT. The register only counts once
    /// the firmware arms it, so this stays zero for an image that never does,
    /// and the gap between it and `elapsed` is exactly the time that passed
    /// while nothing was watching.
    cycles: u64 = 0,
    /// SysTick periods that elapsed.
    ticks: u64 = 0,
    /// Periods that pended the SysTick exception (TICKINT was set).
    pends: u64 = 0,
    /// Periods a single boundary swallowed: wraps that happened but raised
    /// nothing the firmware could count, because COUNTFLAG and the pend bit
    /// are single latches and the handler cannot run mid-stretch. Time the
    /// firmware is owed and will never be paid.
    collapsed: u64 = 0,
    /// Boundaries cut short because the firmware armed or re-armed SysTick
    /// inside them. Each one is a stretch of execution whose time is not
    /// charged, which is the price of not swallowing the periods it covered.
    rearms: u64 = 0,
    /// Set by src/chip/core/cpu/systick_cut.zig when one of those stores lands, and
    /// taken by the run loop at the boundary it caused.
    restart: bool = false,

    /// The hook saw a store that re-sized the period. Counted and latched;
    /// the run loop is what acts on it.
    pub fn armed(self: *Clocks) void {
        self.rearms += 1;
        self.restart = true;
    }

    /// Take the latch, so one store ends one boundary.
    pub fn took(self: *Clocks) bool {
        const hit = self.restart;
        self.restart = false;
        return hit;
    }

    /// How many core cycles apart the armed SysTick periods are, or zero when
    /// nothing is armed to ask for a boundary at all.
    ///
    /// The run loop reads this to keep a boundary from being wider than the
    /// period it is meant to deliver. A wrap sets COUNTFLAG and pends the
    /// exception, and both are single bits: several wraps inside one stretch
    /// of execution collapse into one. On the part each period raises its
    /// own, so a firmware counting them (`s_tick_ms` in ra8_time.c, which
    /// `ra8_delay_ms` then loops on) advances once where the part advances it
    /// many times, and every delay built on it runs long by that ratio.
    ///
    /// The period is reload + 1 core cycles. A disabled counter or a zero
    /// reload never wraps and asks for nothing.
    pub fn period(self: *const Clocks, core: anytype) u32 {
        if (!self.words.present) return 0;
        const csr = core.readWord(self.words.csr) catch return 0;
        if (csr & csr_enable == 0) return 0;
        const reload = (core.readWord(self.words.rvr) catch return 0) & counter_mask;
        if (reload == 0) return 0;
        return reload + 1;
    }

    /// How many core cycles until the armed counter next wraps, or zero
    /// when it never will. A counter at CVR reaches zero on its CVR-th tick,
    /// or a full period after it was left at zero (`wrap`, RA8EMU-657), so
    /// this, not `period()`, is the edge a sleeping stretch may
    /// widen to: a stretch sized by the full period from a counter already
    /// part way down overshoots the next wrap and, run after run, swallows
    /// one (RA8EMU-618).
    pub fn untilWrap(self: *const Clocks, core: anytype) u32 {
        if (self.period(core) == 0) return 0;
        const current = (core.readWord(self.words.cvr) catch return 0) & counter_mask;
        return if (current != 0) current else self.period(core);
    }

    /// Charge `cycles` worth of time. `core` is anything that can read
    /// and write a PPB word; the engine is one.
    ///
    /// The run's own count moves first and always. The two bases below are
    /// the firmware's, and each has its own opt-in: DWT_CYCCNT counts only
    /// once the firmware arms it, and SysTick only once it is enabled with a
    /// reload. An image that arms neither still spends time here, and saying
    /// so is the difference between a run that did nothing and a run whose
    /// firmware asked for no clock.
    pub fn advance(self: *Clocks, core: anytype, cycles: u32) !void {
        self.elapsed += cycles;
        try self.advanceCycleCounter(core, cycles);
        try self.advanceSysTick(core, cycles);
    }

    /// DWT_CYCCNT counts only while DEMCR.TRCENA and DWT_CTRL.CYCCNTENA are
    /// both set (DDI0553 D1.2.1), which is what `ra8_time_init` arms. An app
    /// that never enables it sees the counter stay where the firmware left it,
    /// so this is inert until the firmware opts in. Read-modify-write, so a
    /// firmware `DWT->CYCCNT = 0` is honoured and the count resumes from there.
    fn advanceCycleCounter(self: *Clocks, core: anytype, instructions: u32) !void {
        if (try core.readWord(memmap.scb.demcr) & demcr_trcena == 0) return;
        if (try core.readWord(memmap.dwt.ctrl) & dwt_ctrl_cyccntena == 0) return;
        const current = try core.readWord(memmap.dwt.cyccnt);
        try core.writeWord(memmap.dwt.cyccnt, current +% instructions);
        self.cycles += instructions;
    }

    /// SysTick counts down from SYST_RVR, wraps to the reload, and sets
    /// COUNTFLAG on every wrap; with TICKINT set a wrap also pends the SysTick
    /// exception in ICSR. Taking that exception is the NVIC's job, so the pend
    /// bit is left standing for it.
    ///
    /// Both of those are single bits, and the handler cannot run part way
    /// through a stretch, so a stretch covering several periods delivers one.
    /// `period()` below is what normally keeps a boundary from being wider
    /// than the period it carries, but it stops following the period at
    /// `cadence.floor`: under that the collapse is deliberate, and every
    /// period past the first is one the firmware is never told about. A
    /// firmware counting them (`s_tick_ms` in ra8_time.c, which `ra8_delay_ms`
    /// then loops on) advances once where the part advances it many times, so
    /// every delay built on it runs long by that ratio. Deliberate is not the
    /// same as harmless, so the ones that go missing are counted.
    ///
    /// COUNTFLAG is cleared by a read of SYST_CSR on hardware. A plain-RAM PPB
    /// cannot see reads, so it is cleared at the next chunk boundary instead:
    /// a poll gets one chunk to observe each wrap, and a firmware that never
    /// polls does not accumulate a flag that was never true for a whole period.
    pub fn advanceSysTick(self: *Clocks, core: anytype, instructions: u32) !void {
        if (!self.words.present) return;
        const csr = try core.readWord(self.words.csr);
        var next = csr & ~csr_countflag;
        defer_write: {
            if (csr & csr_enable == 0) break :defer_write; // disabled: the counter holds.
            const reload = try core.readWord(self.words.rvr) & counter_mask;
            if (reload == 0) break :defer_write; // a zero reload never wraps.
            const current = try core.readWord(self.words.cvr) & counter_mask;
            const wrapped = wrap(current, reload, instructions);
            try core.writeWord(self.words.cvr, wrapped.value);
            if (wrapped.periods == 0) break :defer_write;
            self.ticks += wrapped.periods;
            self.collapsed += wrapped.periods - 1;
            next |= csr_countflag;
            if (csr & csr_tickint != 0) {
                const icsr = try core.readWord(self.words.icsr);
                try core.writeWord(self.words.icsr, icsr | icsr_pendstset);
                self.pends += 1;
            }
        }
        if (next != csr) try core.writeWord(self.words.csr, next);
    }
};

const Wrapped = struct { value: u32, periods: u64 };

/// Where a counter at `current` lands after `count` ticks, and how many times
/// it reached zero on the way. Per the Armv8-M SysTick description (Arm
/// Cortex-M85 and M33 Generic User Guides, "System timer, SysTick"), the
/// counter counts down to zero, reloads from RVR on the next tick, and sets
/// COUNTFLAG when it transitions to zero. So a period is reload + 1 ticks,
/// a counter at CVR > 0 first reaches zero on its CVR-th tick, and a counter
/// at zero (CVR written, which also clears COUNTFLAG) only reloads on its
/// first tick and first reaches zero a full period later (RA8EMU-657).
pub fn wrap(current: u32, reload: u32, count: u32) Wrapped {
    const period: u64 = @as(u64, reload) + 1;
    const first: u64 = if (current != 0) current else period;
    const periods: u64 = if (count < first) 0 else 1 + (@as(u64, count) - first) / period;
    if (count <= current) return .{ .value = current - count, .periods = periods };
    const past: u64 = @as(u64, count) - current - 1;
    return .{ .value = reload - @as(u32, @intCast(past % period)), .periods = periods };
}

const test_memmap = chip_root.core.memmap;

const mod = @This();

const test_Clocks = mod.Clocks;

const test_Wrapped = mod.Wrapped;

const test_csr_countflag = mod.csr_countflag;

const test_csr_enable = mod.csr_enable;

const test_csr_tickint = mod.csr_tickint;

const test_demcr_trcena = mod.demcr_trcena;

const test_dwt_ctrl_cyccntena = mod.dwt_ctrl_cyccntena;

const test_icsr_pendstset = mod.icsr_pendstset;

const test_wrap = mod.wrap;

const observe = mod.observe;

const Observed = mod.Observed;

/// A stand-in for the PPB words this model reads and writes, so the model can
/// be tested without a CPU behind it.
const FakePpb = struct {
    words: std.AutoHashMap(u32, u32),

    fn init(allocator: std.mem.Allocator) FakePpb {
        return .{ .words = std.AutoHashMap(u32, u32).init(allocator) };
    }

    fn deinit(self: *FakePpb) void {
        self.words.deinit();
    }

    pub fn readWord(self: *FakePpb, address: u32) !u32 {
        return self.words.get(address) orelse 0;
    }

    pub fn writeWord(self: *FakePpb, address: u32, value: u32) !void {
        try self.words.put(address, value);
    }

    fn armCycleCounter(self: *FakePpb) !void {
        try self.writeWord(test_memmap.scb.demcr, test_demcr_trcena);
        try self.writeWord(test_memmap.dwt.ctrl, test_dwt_ctrl_cyccntena);
    }

    fn armSysTick(self: *FakePpb, reload: u32, csr: u32) !void {
        try self.writeWord(test_memmap.syst.rvr, reload);
        try self.writeWord(test_memmap.syst.cvr, reload);
        try self.writeWord(test_memmap.syst.csr, csr);
    }
};

test "the cycle counter stays where the firmware left it until it is enabled" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 1000);
    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.dwt.cyccnt));

    // The trace subsystem alone is not enough: CYCCNTENA gates it too.
    try ppb.writeWord(test_memmap.scb.demcr, test_demcr_trcena);
    try clocks.advance(&ppb, 1000);
    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.dwt.cyccnt));
    try std.testing.expectEqual(@as(u64, 0), clocks.cycles);
    // The run still spent the time: two advances of 1000 each.
    try std.testing.expectEqual(@as(u64, 2000), clocks.elapsed);
}

test "the run's own count moves for an image that arms no clock at all" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var clocks = test_Clocks{};

    // No DWT, no SysTick: the shape of every ThreadX image in this corpus.
    try clocks.advance(&ppb, 200_000);
    try std.testing.expectEqual(@as(u64, 0), clocks.cycles);
    try std.testing.expectEqual(@as(u64, 0), clocks.ticks);
    try std.testing.expectEqual(@as(u64, 200_000), clocks.elapsed);
}

test "arming the cycle counter late leaves the two counts apart by the gap" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 1000);
    try ppb.armCycleCounter();
    try clocks.advance(&ppb, 1000);

    // Elapsed counts both chunks; DWT only the one it was armed for, and the
    // difference is exactly the time that passed while nothing was watching.
    try std.testing.expectEqual(@as(u64, 2000), clocks.elapsed);
    try std.testing.expectEqual(@as(u64, 1000), clocks.cycles);
}

test "an enabled cycle counter is charged the chunk it ran" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armCycleCounter();
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 500_000);
    try clocks.advance(&ppb, 500_000);
    try std.testing.expectEqual(@as(u32, 1_000_000), try ppb.readWord(test_memmap.dwt.cyccnt));
    try std.testing.expectEqual(@as(u64, 1_000_000), clocks.cycles);
    // Armed from the start, so the two agree.
    try std.testing.expectEqual(clocks.elapsed, clocks.cycles);
}

test "a firmware reset of the cycle counter is honoured and the count resumes" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armCycleCounter();
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 400);
    try ppb.writeWord(test_memmap.dwt.cyccnt, 0); // what ra8_time_init does.
    try clocks.advance(&ppb, 400);
    try std.testing.expectEqual(@as(u32, 400), try ppb.readWord(test_memmap.dwt.cyccnt));
}

test "a disabled SysTick does not count" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(999, 0);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 5000);
    try std.testing.expectEqual(@as(u32, 999), try ppb.readWord(test_memmap.syst.cvr));
    try std.testing.expectEqual(@as(u64, 0), clocks.ticks);
    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.syst.csr) & test_csr_countflag);
}

test "a chunk shorter than the counter just decrements it" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(999, test_csr_enable);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 100);
    try std.testing.expectEqual(@as(u32, 899), try ppb.readWord(test_memmap.syst.cvr));
    try std.testing.expectEqual(@as(u64, 0), clocks.ticks);
    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.syst.csr) & test_csr_countflag);
}

test "a wrap reloads the counter and raises COUNTFLAG" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(99, test_csr_enable);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 150);
    try std.testing.expectEqual(@as(u64, 1), clocks.ticks);
    try std.testing.expectEqual(@as(u32, 49), try ppb.readWord(test_memmap.syst.cvr));
    try std.testing.expect(try ppb.readWord(test_memmap.syst.csr) & test_csr_countflag != 0);
}

test "COUNTFLAG is readable for one chunk and cleared at the next boundary" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(99, test_csr_enable);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 150);
    try std.testing.expect(try ppb.readWord(test_memmap.syst.csr) & test_csr_countflag != 0);
    try clocks.advance(&ppb, 10);
    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.syst.csr) & test_csr_countflag);
    // Clearing the flag leaves the rest of SYST_CSR alone.
    try std.testing.expect(try ppb.readWord(test_memmap.syst.csr) & test_csr_enable != 0);
}

test "every period inside one chunk is counted" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(99, test_csr_enable);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 1000);
    try std.testing.expectEqual(@as(u64, 10), clocks.ticks);
}

test "a wrap pends the SysTick exception only when TICKINT is set" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(99, test_csr_enable);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 150);
    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.scb.icsr) & test_icsr_pendstset);
    try std.testing.expectEqual(@as(u64, 0), clocks.pends);

    try ppb.armSysTick(99, test_csr_enable | test_csr_tickint);
    try clocks.advance(&ppb, 150);
    try std.testing.expect(try ppb.readWord(test_memmap.scb.icsr) & test_icsr_pendstset != 0);
    try std.testing.expectEqual(@as(u64, 1), clocks.pends);
}

test "a zero reload never wraps" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(0, test_csr_enable | test_csr_tickint);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 5000);
    try std.testing.expectEqual(@as(u64, 0), clocks.ticks);
    try std.testing.expectEqual(@as(u32, 0), try ppb.readWord(test_memmap.scb.icsr) & test_icsr_pendstset);
}

test "the counter lands where the architecture says after a long chunk" {
    // 24-bit reload, a chunk longer than several periods: the landing value is
    // the reload minus however far past the last wrap the chunk went.
    try std.testing.expectEqual(test_Wrapped{ .value = 7, .periods = 0 }, test_wrap(10, 99, 3));
    try std.testing.expectEqual(test_Wrapped{ .value = 99, .periods = 1 }, test_wrap(10, 99, 11));
    try std.testing.expectEqual(test_Wrapped{ .value = 98, .periods = 1 }, test_wrap(10, 99, 12));
    try std.testing.expectEqual(test_Wrapped{ .value = 99, .periods = 2 }, test_wrap(10, 99, 111));
    // Zero is reached on the CVR-th tick (RA8EMU-657).
    try std.testing.expectEqual(test_Wrapped{ .value = 0, .periods = 1 }, test_wrap(10, 99, 10));
    // From a written zero the first tick only reloads; zero comes a period later.
    try std.testing.expectEqual(test_Wrapped{ .value = 99, .periods = 0 }, test_wrap(0, 99, 1));
    try std.testing.expectEqual(test_Wrapped{ .value = 0, .periods = 1 }, test_wrap(0, 99, 100));
    try std.testing.expectEqual(test_Wrapped{ .value = 99, .periods = 1 }, test_wrap(0, 99, 101));
}

test "an armed SysTick asks for a boundary one period wide" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(8_399, test_csr_enable | test_csr_tickint);
    const clocks = test_Clocks{};
    try std.testing.expectEqual(@as(u32, 8_400), clocks.period(&ppb));
}

test "a disabled SysTick asks for nothing" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(8_399, 0);
    const clocks = test_Clocks{};
    try std.testing.expectEqual(@as(u32, 0), clocks.period(&ppb));
}

test "a zero reload never wraps, so it asks for nothing" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(0, test_csr_enable | test_csr_tickint);
    const clocks = test_Clocks{};
    try std.testing.expectEqual(@as(u32, 0), clocks.period(&ppb));
}

test "the period a counting SysTick asks for ignores TICKINT" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(999, test_csr_enable);
    const clocks = test_Clocks{};
    try std.testing.expectEqual(@as(u32, 1_000), clocks.period(&ppb));
}

test "one boundary per period pends every period rather than collapsing them" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    var collapsed = test_Clocks{};
    try ppb.armSysTick(999, test_csr_enable | test_csr_tickint);
    try collapsed.advance(&ppb, 6_000);
    try std.testing.expectEqual(@as(u64, 6), collapsed.ticks);
    try std.testing.expectEqual(@as(u64, 1), collapsed.pends);

    var followed = test_Clocks{};
    try ppb.armSysTick(999, test_csr_enable | test_csr_tickint);
    for (0..6) |_| {
        try followed.advance(&ppb, 1_000);
    }
    try std.testing.expectEqual(@as(u64, 6), followed.ticks);
    try std.testing.expectEqual(@as(u64, 6), followed.pends);
}

test "a stretch covering one period tells the firmware about all of it" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(999, test_csr_enable | test_csr_tickint);
    var clocks = test_Clocks{};

    // A period is reload + 1 ticks, so exactly one wrap.
    try clocks.advance(&ppb, 1000);
    try std.testing.expectEqual(@as(u64, 1), clocks.ticks);
    try std.testing.expectEqual(@as(u64, 1), clocks.pends);
    try std.testing.expectEqual(@as(u64, 0), clocks.collapsed);
}

test "a stretch covering several periods raises for one and counts the rest" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(99, test_csr_enable | test_csr_tickint);
    var clocks = test_Clocks{};

    // Ten periods of 100 ticks inside one stretch. COUNTFLAG and the pend
    // bit are single latches and the handler cannot run part way through, so
    // the firmware is told about one of the ten.
    try clocks.advance(&ppb, 1000);
    try std.testing.expectEqual(@as(u64, 10), clocks.ticks);
    try std.testing.expectEqual(@as(u64, 1), clocks.pends);
    try std.testing.expectEqual(@as(u64, 9), clocks.collapsed);
}

test "the collapse is counted whether or not the firmware asked for the interrupt" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    // TICKINT clear: no pend, but COUNTFLAG is still a single bit, so a
    // firmware polling it loses the same periods.
    try ppb.armSysTick(99, test_csr_enable);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 500);
    try std.testing.expectEqual(@as(u64, 5), clocks.ticks);
    try std.testing.expectEqual(@as(u64, 0), clocks.pends);
    try std.testing.expectEqual(@as(u64, 4), clocks.collapsed);
}

test "a stretch too short to wrap owes the firmware nothing" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(999, test_csr_enable | test_csr_tickint);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 400);
    try std.testing.expectEqual(@as(u64, 0), clocks.ticks);
    try std.testing.expectEqual(@as(u64, 0), clocks.collapsed);
}

test "a disabled counter collapses nothing" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(9, test_csr_tickint);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 10_000);
    try std.testing.expectEqual(@as(u64, 0), clocks.ticks);
    try std.testing.expectEqual(@as(u64, 0), clocks.collapsed);
}

test "the collapse accumulates across stretches" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    try ppb.armSysTick(99, test_csr_enable | test_csr_tickint);
    var clocks = test_Clocks{};

    try clocks.advance(&ppb, 300);
    try clocks.advance(&ppb, 300);
    try std.testing.expectEqual(@as(u64, 6), clocks.ticks);
    try std.testing.expectEqual(@as(u64, 2), clocks.pends);
    try std.testing.expectEqual(@as(u64, 4), clocks.collapsed);
}

test "one arming store ends one boundary" {
    var clock = test_Clocks{};
    try std.testing.expect(!clock.took());
    clock.armed();
    try std.testing.expectEqual(@as(u64, 1), clock.rearms);
    try std.testing.expect(clock.took());
    // Taken once: the latch does not end the boundary after it as well.
    try std.testing.expect(!clock.took());
    try std.testing.expectEqual(@as(u64, 1), clock.rearms);
}

test "a base on the Non-secure words counts the alias timer and leaves the normal one" {
    var ppb = FakePpb.init(std.testing.allocator);
    defer ppb.deinit();
    const ns = mod.Words.non_secure;
    try std.testing.expectEqual(@as(u32, 0xE002_E010), ns.csr);
    try ppb.writeWord(ns.rvr, 99);
    try ppb.writeWord(ns.cvr, 99);
    try ppb.writeWord(ns.csr, test_csr_enable);
    try ppb.armSysTick(999, test_csr_enable);
    var clocks = test_Clocks{ .words = ns };

    try std.testing.expectEqual(@as(u32, 100), clocks.period(&ppb));
    try clocks.advance(&ppb, 150);
    try std.testing.expectEqual(@as(u64, 1), clocks.ticks);
    try std.testing.expect(try ppb.readWord(ns.csr) & test_csr_countflag != 0);
    try std.testing.expectEqual(@as(u32, 999), try ppb.readWord(test_memmap.syst.cvr));
    try std.testing.expectEqual(test_csr_enable, try ppb.readWord(test_memmap.syst.csr));
}

test {
    _ = event_queue;
    _ = systick_due;
}
