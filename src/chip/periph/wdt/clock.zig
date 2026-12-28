//! How fast WDT0 counts, in run-loop ticks per watchdog count.
//!
//! The firmware measured it, so this model takes the bench's number rather
//! than the manual's. examples/ek_ra8d2/hw_validated/hil/wdt_window_demo/
//! src/main.c records it next to its window bounds: "the WWDT counts on a
//! ~40 Hz base clock (chip's WDT clock source -- not PCLKB despite the HUM
//! nomenclature), so the 1024-cycle period runs ~25 s", with CKS at /4.
//! wdt_supervisor_demo programmes the same TOPS and CKS and refreshes every
//! 50 ms, so on the bench it never comes near underflow.
//!
//! The model before this counted one watchdog cycle per 3906 instructions,
//! dev's 128 cycles per 500000-instruction chunk, which made that 25 s
//! period about 4 ms and had the supervisor underflow after every refresh.
//!
//! The divider still scales the rate: ra8_hal/wdt.zig names CKS a divider of the
//! counter's clock, and the bench figure is the /4 point of it. That other
//! dividers scale from /4 the way their names say is the manual's claim, not
//! a bench reading, and is the one inference here.
const std = @import("std");

const cadence = @import("../../core/cadence.zig");
const timebase = @import("../time/timebase.zig");

const chip_root = @import("../../root.zig");

/// Virtual ns one run-loop tick (a full chunk boundary) stands for on the
/// time base. A due time built from it lands on the very boundary the
/// per-tick pacing fires on, so moving the watchdogs onto the event queue
/// (RA8EMU-179, slice RA8EMU-514) leaves the corpus where it is.
pub const ns_per_tick: u64 = @as(u64, cadence.instructions) * timebase.ns_per_s / timebase.default_hz;

/// The event-queue ids the two watchdogs schedule their underflow under,
/// and the WDT its next refresh-window edge (RA8EMU-587).
pub const queue_id = struct {
    pub const wdt: u16 = 0x0B00;
    pub const iwdt: u16 = 0x0B01;
    pub const wdt_window: u16 = 0x0B02;
};

/// Whole run-loop ticks in `elapsed_ns`, the leftover carried in `carry`
/// so a run of short (narrowed) boundaries adds up to the ticks one long
/// boundary would have counted.
pub fn ticksIn(carry: *u64, elapsed_ns: u64) u64 {
    const total: u128 = @as(u128, carry.*) + elapsed_ns;
    carry.* = @intCast(total % ns_per_tick);
    return @intCast(@min(total / ns_per_tick, std.math.maxInt(u64)));
}

/// The bench reading, and the divider it was taken at.
pub const bench = struct {
    const counts_per_second: u32 = 40;
    pub const divider: u32 = 4;
};

/// Modelled instructions per second: src/interfaces/cli/cli.zig budgets
/// 1_000_000 instructions per millisecond.
const instructions_per_second: u64 = 1_000_000_000;

/// CKS[3:0] to its divider. ra8_hal/wdt.zig lists the six legal encodings
/// (HUM Ch 27.2.2 p 1258); the rest are "setting prohibited" and count at
/// the bench rate, which is also what an unprogrammed CKS of zero gets.
pub fn divider(cks: u4) u32 {
    return switch (cks) {
        0x1 => 4,
        0x4 => 64,
        0xF => 128,
        0x6 => 512,
        0x7 => 2048,
        0x8 => 8192,
        else => bench.divider,
    };
}

/// Run-loop ticks between two watchdog counts at this divider.
pub fn ticksPerCount(cks: u4) u32 {
    const per_count = instructions_per_second * divider(cks) /
        (@as(u64, bench.counts_per_second) * bench.divider);
    return @intCast(@max(1, per_count / cadence.instructions));
}

const clock = @This();

test "CKS /4 counts at the bench's 40 Hz: 500 ticks of 50000 instructions" {
    try std.testing.expectEqual(@as(u32, 500), clock.ticksPerCount(0x1));
}

test "the six legal encodings decode to the dividers ra8_hal/wdt.zig names" {
    const pairs = [_][2]u32{ .{ 0x1, 4 }, .{ 0x4, 64 }, .{ 0xF, 128 }, .{ 0x6, 512 }, .{ 0x7, 2048 }, .{ 0x8, 8192 } };
    for (pairs) |pair| {
        try std.testing.expectEqual(pair[1], clock.divider(@intCast(pair[0])));
    }
}

test "a larger divider counts proportionally slower" {
    try std.testing.expectEqual(clock.ticksPerCount(0x1) * 2048, clock.ticksPerCount(0x8));
}

test "a prohibited encoding counts at the bench rate" {
    try std.testing.expectEqual(clock.ticksPerCount(0x1), clock.ticksPerCount(0x0));
    try std.testing.expectEqual(clock.ticksPerCount(0x1), clock.ticksPerCount(0x2));
}

test "a WDT underflow lands on the tick its due time names" {
    const wdt = chip_root.periph.wdt;
    try std.testing.expectEqual(@as(u64, 50_000), clock.ns_per_tick);
    var unit = wdt.Wdt.init();
    try std.testing.expectEqual(@as(?u64, null), unit.underflowDueAt(0));
    unit.wdtcr = wdt.controlWord(0, 0x1, 3, 3);
    unit.armed = true;
    unit.counter = 3;
    unit.pace = 120;
    // Four counts of 500 ticks, less the 120 already paced.
    const due = unit.underflowDueAt(7).?;
    try std.testing.expectEqual(@as(u64, 7 + (4 * 500 - 120) * 50_000), due);
    var now: u64 = 7;
    while (now + clock.ns_per_tick < due) : (now += clock.ns_per_tick) {
        unit.tick();
        try std.testing.expectEqual(@as(u32, 0), unit.underflows);
    }
    unit.tick();
    try std.testing.expectEqual(@as(u32, 1), unit.underflows);
}

test "short boundaries carry their ns until they add up to one tick" {
    var carry: u64 = 0;
    var total: u64 = 0;
    for (0..24) |_| {
        total += clock.ticksIn(&carry, 2_000);
    }
    try std.testing.expectEqual(@as(u64, 0), total);
    try std.testing.expectEqual(@as(u64, 1), clock.ticksIn(&carry, 2_000));
    try std.testing.expectEqual(@as(u64, 0), carry);
    try std.testing.expectEqual(@as(u64, 3), clock.ticksIn(&carry, 3 * clock.ns_per_tick + 5));
    try std.testing.expectEqual(@as(u64, 5), carry);
}

test "the WDT counts the virtual ns that passed, not the boundaries" {
    const wdt = chip_root.periph.wdt;
    var unit = wdt.Wdt.init();
    unit.wdtcr = wdt.controlWord(0, 0x1, 3, 3);
    unit.armed = true;
    unit.counter = 3;
    for (0..25 * 499) |_| {
        unit.tickFor(2_000);
    }
    try std.testing.expectEqual(@as(u32, 3), unit.counter);
    unit.tickFor(25 * 2_000);
    try std.testing.expectEqual(@as(u32, 2), unit.counter);
}

test "an armed WDT puts its underflow on the queue under its own id, a disarmed one takes it off" {
    const wdt = chip_root.periph.wdt;
    var queue = chip_root.periph.clocks.event_queue.EventQueue{};
    var unit = wdt.Wdt.init();
    try unit.arm(&queue, 0);
    try std.testing.expectEqual(@as(?u64, null), queue.next());
    unit.wdtcr = wdt.controlWord(0, 0x1, 3, 3);
    unit.armed = true;
    unit.counter = 3;
    try unit.arm(&queue, 100);
    try std.testing.expectEqual(unit.underflowDueAt(100), queue.next());
    try std.testing.expectEqual(clock.queue_id.wdt, queue.items[0].id);
    // A refresh moves it rather than stacking a second entry.
    unit.counter = 9;
    try unit.arm(&queue, 200);
    try std.testing.expectEqual(@as(usize, 1), queue.count);
    try std.testing.expectEqual(unit.underflowDueAt(200), queue.next());
    unit.armed = false;
    try unit.arm(&queue, 300);
    try std.testing.expectEqual(@as(usize, 0), queue.count);
}

fn windowed(pace: u32) chip_root.periph.wdt.Wdt {
    const wdt = chip_root.periph.wdt;
    var unit = wdt.Wdt.init();
    // wdt_window_demo's window: 1024 counts, /4, open 768 down to 256.
    unit.wdtcr = wdt.controlWord(0, 0x1, 2, 2);
    unit.armed = true;
    unit.counter = unit.reload();
    unit.pace = pace;
    return unit;
}

test "the WDT window opens and closes at the virtual ns its edges name" {
    var unit = windowed(120);
    const edges = unit.windowEdgesAt(9);
    try std.testing.expectEqual(@as(?u64, 9 + ((1023 - 768) * 500 - 120) * 50_000), edges.opens_at);
    try std.testing.expectEqual(@as(?u64, 9 + ((1023 - 255) * 500 - 120) * 50_000), edges.closes_at);
    var now: u64 = 9;
    while (now < edges.closes_at.?) : (now += clock.ns_per_tick) {
        const inside = now >= edges.opens_at.?;
        try std.testing.expectEqual(inside, unit.windowOpen());
        unit.tick();
    }
    try std.testing.expect(!unit.windowOpen());
}

test "a window open to underflow has no closing edge, and a disarmed WDT has neither" {
    const wdt = chip_root.periph.wdt;
    var unit = windowed(0);
    unit.wdtcr = wdt.controlWord(0, 0x1, 2, 3);
    try std.testing.expect(unit.windowEdgesAt(0).opens_at != null);
    try std.testing.expectEqual(@as(?u64, null), unit.windowEdgesAt(0).closes_at);
    unit.counter = 700;
    try std.testing.expectEqual(@as(?u64, null), unit.windowEdgesAt(0).opens_at);
    unit.armed = false;
    try std.testing.expectEqual(wdt.WindowEdges{}, unit.windowEdgesAt(0));
}

test "the WDT queues its next window edge beside its underflow" {
    var queue = chip_root.periph.clocks.event_queue.EventQueue{};
    var unit = windowed(0);
    try unit.arm(&queue, 0);
    try std.testing.expectEqual(@as(usize, 2), queue.count);
    try std.testing.expectEqual(unit.windowEdgesAt(0).opens_at, queue.next());
    try std.testing.expectEqual(clock.queue_id.wdt_window, queue.items[0].id);
    // Inside the window the next edge is where it closes.
    unit.counter = 500;
    try unit.arm(&queue, 0);
    try std.testing.expectEqual(@as(usize, 2), queue.count);
    try std.testing.expectEqual(unit.windowEdgesAt(0).closes_at, queue.next());
}

test "ticksIn widens carry addition to u128 without overflow at maxInt(u64)" {
    var carry: u64 = clock.ns_per_tick - 1;
    const ticks = clock.ticksIn(&carry, std.math.maxInt(u64));
    try std.testing.expect(ticks > 0);
    try std.testing.expect(carry < clock.ns_per_tick);
}
