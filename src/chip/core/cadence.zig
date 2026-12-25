//! How finely modelled time advances: the boundary between chunks.
//!
//! Nothing inside this model moves on its own. The core runs a stretch of
//! instructions with the peripherals frozen, and time passes only where that
//! stretch ends: the board ticks, a counter advances, a due event is raised,
//! and the controller picks. That end is a boundary, and how many
//! instructions sit between two of them is the whole resolution of modelled
//! time.
//!
//! dev runs 500000 instructions between boundaries (k_run_chunk_insns) and
//! this tree carried that number over. It is too coarse for the way firmware
//! actually waits. A driver polls a register inside a bounded loop, and the
//! bounds are counted in iterations rather than in time: ra8_epaper's LUT
//! wait gives up after 200000 reads, and the timer image in this tree gives
//! GTCNT 400000. A loop like that is a few instructions wide, so 400000
//! iterations is a couple of million instructions, which at a 500000-wide
//! boundary is three or four ticks in total. The counter the firmware is
//! watching moves three times while it is read four hundred thousand times,
//! and an image that would pass on the bench in microseconds burns its whole
//! budget and reports a timer that never arrived.
//!
//! The boundary is `instructions` wide instead, which puts the modelled
//! peripheral rate near the part rather than far below it: the GPT advances
//! `gpt.step_per_tick` (16385) per boundary, so a tenth of the old spacing is
//! about a third of a count per instruction, and silicon counting at PCLKD
//! against a core at roughly one instruction per cycle is the same order.
//! Normally the clocks charge one cycle per instruction. A `--ms` run instead
//! prices that fixed instruction cadence in cycles at the image's running
//! core clock, so its elapsed-cycle report follows the image without changing
//! the instruction safety ceiling.
const std = @import("std");

const chip_root = @import("../root.zig");

/// Instructions between two boundaries.
pub const instructions: u32 = 50_000;

/// The narrowest a boundary is allowed to get when a timed event asks for
/// one finer than `instructions`. A reload of a handful of ticks would
/// otherwise put a boundary every few instructions and spend the whole run
/// in per-boundary work; below this the model stops following the period and
/// the collapse it causes is the firmware's own to see.
pub const floor: u32 = 2_000;

/// The boundary a run starts from.
///
/// Three sources, in order. An explicit width (`--chunk`) wins, because the
/// only reason to ask for one is to find out whether a result depends on
/// where the boundaries fall, and a time base quietly overriding it would
/// defeat exactly that. Otherwise the time base's own width, which is what
/// a clocked run has always used. Otherwise the default above.
///
/// A width of zero is refused rather than honoured: a boundary every no
/// instructions is not a finer model, it is a loop that never advances.
fn configuredFrom(asked: ?u32, clock: ?u32) Cadence {
    if (asked) |width| {
        if (width > 0) return .{ .per_boundary = width };
    }
    if (clock) |width| {
        if (width > 0) return .{ .per_boundary = width };
    }
    return .{ .per_boundary = instructions };
}

/// The boundary policy of one run. A field rather than a bare constant so a
/// test can run a short boundary, which is also what the engine reads off the
/// time base.
pub const Cadence = struct {
    per_boundary: u32 = instructions,

    /// Narrow this boundary to `period` when a timed event repeats faster
    /// than the boundary does, bounded by `floor`. A boundary wider than the
    /// period it is meant to deliver collapses periods into one: the counter
    /// they drive advances once where the part advances it many times, and a
    /// firmware counting those periods loses the difference. Widening never
    /// happens here, so a caller asking for a period longer than the
    /// boundary keeps the boundary.
    pub fn narrowedTo(self: Cadence, period: u32) Cadence {
        if (period == 0 or period >= self.per_boundary) return self;
        return .{ .per_boundary = @max(floor, period) };
    }

    /// The next stretch to execute: a whole boundary, or whatever is left of
    /// the budget when less than one remains.
    pub fn chunk(self: Cadence, remaining: usize) usize {
        return @min(remaining, @as(usize, self.per_boundary));
    }

    /// Whether a boundary follows the stretch that leaves `remaining` behind.
    /// A spent budget does not get one: there would be no room to run what it
    /// raised, and a run that ended inside an exception it never entered is
    /// worse than one that ended a tick early.
    pub fn closes(_: Cadence, remaining: usize) bool {
        return remaining != 0;
    }

    /// How many boundaries a budget passes through, which is how many times
    /// the board ticks in a run of that length.
    pub fn boundaries(self: Cadence, budget: usize) usize {
        if (self.per_boundary == 0) return 0;
        const whole = budget / @as(usize, self.per_boundary);
        return if (budget % @as(usize, self.per_boundary) == 0 and whole > 0) whole - 1 else whole;
    }
};

const cadence = @This();

test "the default boundary is narrower than dev's chunk" {
    try std.testing.expect(cadence.instructions < 500_000);
}

test "a whole boundary is taken when the budget allows" {
    const pace = cadence.Cadence{};
    try std.testing.expectEqual(@as(usize, cadence.instructions), pace.chunk(1_000_000));
}

test "the last stretch is what is left of the budget" {
    const pace = cadence.Cadence{ .per_boundary = 1000 };
    try std.testing.expectEqual(@as(usize, 250), pace.chunk(250));
}

test "a stretch exactly one boundary wide is one boundary" {
    const pace = cadence.Cadence{ .per_boundary = 1000 };
    try std.testing.expectEqual(@as(usize, 1000), pace.chunk(1000));
}

test "a spent budget closes no boundary" {
    const pace = cadence.Cadence{};
    try std.testing.expect(!pace.closes(0));
}

test "a budget with anything left closes one" {
    const pace = cadence.Cadence{};
    try std.testing.expect(pace.closes(1));
}

test "a budget of exactly one boundary ticks nothing" {
    const pace = cadence.Cadence{ .per_boundary = 1000 };
    try std.testing.expectEqual(@as(usize, 0), pace.boundaries(1000));
}

test "a budget of two boundaries ticks once" {
    const pace = cadence.Cadence{ .per_boundary = 1000 };
    try std.testing.expectEqual(@as(usize, 1), pace.boundaries(2000));
}

test "a partial last stretch still ticks after the whole ones" {
    const pace = cadence.Cadence{ .per_boundary = 1000 };
    try std.testing.expectEqual(@as(usize, 2), pace.boundaries(2500));
}

test "a budget shorter than one boundary ticks nothing" {
    const pace = cadence.Cadence{ .per_boundary = 1000 };
    try std.testing.expectEqual(@as(usize, 0), pace.boundaries(999));
}

test "an empty budget ticks nothing" {
    const pace = cadence.Cadence{ .per_boundary = 1000 };
    try std.testing.expectEqual(@as(usize, 0), pace.boundaries(0));
}

test "a zero boundary ticks nothing rather than dividing by it" {
    const pace = cadence.Cadence{ .per_boundary = 0 };
    try std.testing.expectEqual(@as(usize, 0), pace.boundaries(10_000));
}

test "the default budget passes through enough boundaries for a bounded poll" {
    const pace = cadence.Cadence{};
    // The timer image polls GTCNT 400000 times; at dev's 500000-wide chunk
    // the whole default budget was three ticks.
    try std.testing.expect(pace.boundaries(2_000_000) >= 20);
}

test "the clocks charge a boundary's worth of instructions per boundary" {
    try std.testing.expectEqual(cadence.instructions, chip_root.periph.clocks.chunk_instructions);
}

test "boundaries and chunks agree on how a budget is cut" {
    const pace = cadence.Cadence{ .per_boundary = 64 };
    var remaining: usize = 1000;
    var ticks: usize = 0;
    while (remaining > 0) {
        remaining -= pace.chunk(remaining);
        if (!pace.closes(remaining)) break;
        ticks += 1;
    }
    try std.testing.expectEqual(pace.boundaries(1000), ticks);
}

test "a boundary narrows to a period finer than it" {
    const pace = cadence.Cadence{ .per_boundary = 50_000 };
    try std.testing.expectEqual(@as(u32, 8_401), pace.narrowedTo(8_401).per_boundary);
}

test "a boundary is never widened to a longer period" {
    const pace = cadence.Cadence{ .per_boundary = 50_000 };
    try std.testing.expectEqual(@as(u32, 50_000), pace.narrowedTo(200_000).per_boundary);
    try std.testing.expectEqual(@as(u32, 50_000), pace.narrowedTo(50_000).per_boundary);
}

test "nothing armed leaves the boundary alone" {
    const pace = cadence.Cadence{ .per_boundary = 50_000 };
    try std.testing.expectEqual(@as(u32, 50_000), pace.narrowedTo(0).per_boundary);
}

test "a period under the floor narrows only to the floor" {
    const pace = cadence.Cadence{ .per_boundary = 50_000 };
    try std.testing.expectEqual(cadence.floor, pace.narrowedTo(1).per_boundary);
    try std.testing.expectEqual(cadence.floor, pace.narrowedTo(cadence.floor - 1).per_boundary);
}

test "a narrowed boundary delivers one period per chunk" {
    const pace = (cadence.Cadence{ .per_boundary = 50_000 }).narrowedTo(8_401);
    try std.testing.expectEqual(@as(usize, 8_401), pace.chunk(100_000));
}

test "an asked-for boundary wins over the time base" {
    const pace = cadence.configuredFrom(1_000, 50_000);
    try std.testing.expectEqual(@as(u32, 1_000), pace.per_boundary);
}

test "without one, the time base's own width is used" {
    const pace = cadence.configuredFrom(null, 7_500);
    try std.testing.expectEqual(@as(u32, 7_500), pace.per_boundary);
}

test "with neither, the default stands" {
    const pace = cadence.configuredFrom(null, null);
    try std.testing.expectEqual(cadence.instructions, pace.per_boundary);
}

test "a boundary of zero is refused, not honoured" {
    // A boundary every no instructions is a loop that never advances.
    const pace = cadence.configuredFrom(0, 9_000);
    try std.testing.expectEqual(@as(u32, 9_000), pace.per_boundary);
    try std.testing.expectEqual(cadence.instructions, cadence.configuredFrom(0, null).per_boundary);
}

test "configuredFrom refuses zero clock width and falls back to default cadence" {
    try std.testing.expectEqual(cadence.instructions, cadence.configuredFrom(null, 0).per_boundary);
    try std.testing.expectEqual(cadence.instructions, cadence.configuredFrom(0, 0).per_boundary);
}
