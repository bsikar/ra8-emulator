//! When an AGT channel's next underflow is due on the virtual time base
//! (RA8EMU-179, slice RA8EMU-512).
//!
//! The AGT still counts `agt.step_per_tick` per chunk boundary, and a
//! boundary is `cadence.instructions` CPU0 cycles at the time base's rate.
//! So the PCLKB this model already counts at is that ratio, 2048 counts per
//! 50000 ns, 40.96 MHz. Deriving the rate from the stepping instead of
//! taking the part's real PCLKB is what keeps a queued underflow on the very
//! boundary the step lands it on, so moving the AGT onto the event queue
//! does not shift one line of the corpus. The clock tree slice (RA8EMU-515)
//! is where PCLKB becomes the part's real number.
const std = @import("std");

const agt = @import("agt.zig");
const cadence = @import("../../core/cadence.zig");
const clk = @import("clock.zig");
const event_queue = @import("../time/event_queue.zig");
const timebase = @import("../time/timebase.zig");

const chip_root = @import("../../root.zig");

/// The PCLKB rate the per-boundary step stands for.
const pclkb_hz: u64 = @as(u64, agt.step_per_tick) * timebase.default_hz / cadence.instructions;

/// The virtual ns channel `index` next underflows at, from `now_ns`. A
/// stopped channel and a cascaded one (it counts AGT0, not a clock) have
/// nothing due.
pub fn dueAt(channel: agt.Channel, index: usize, now_ns: u64) ?u64 {
    if (!channel.running()) return null;
    const in_ns = clk.underflowInNs(channel.counter, channel.source(index), pclkb_hz) orelse return null;
    return now_ns +| in_ns;
}

/// The queue id channel `index` schedules its underflow under.
fn queueId(index: usize) u16 {
    return queue_id_base + @as(u16, @intCast(index));
}

const queue_id_base: u16 = 0x0A00;

/// Put each running channel's next underflow on `queue`, dropping whatever
/// it had there first. Called at every boundary, so an underflow that just
/// fired, a channel that stopped and a counter or reload firmware rewrote
/// all re-arm without hooking the register writes: the next stretch is
/// sized after this has run.
pub fn arm(timer: *const agt.Agt, queue: *event_queue.EventQueue, now_ns: u64) event_queue.Error!void {
    for (timer.channels, 0..) |channel, index| {
        _ = queue.cancel(queueId(index));
        const at = dueAt(channel, index, now_ns) orelse continue;
        try queue.schedule(at, queueId(index));
    }
}

/// One boundary of counting by virtual time rather than by a fixed step:
/// each channel moves by the PCLKB counts its divider passes between
/// `from_ns` and `to_ns`. Worked out from absolute time, so a boundary a
/// timed event narrowed counts a narrow stretch and nothing is lost to
/// rounding across boundaries. AGT0's underflow still carries into a
/// cascaded AGT1, in index order, as `Agt.tick` does.
pub fn tickFor(timer: *agt.Agt, from_ns: u64, to_ns: u64) void {
    var carried: u16 = 0;
    for (&timer.channels, 0..) |*channel, index| {
        const source = channel.source(index);
        const underflowed = if (source.cascaded())
            channel.tickCascade(carried)
        else
            channel.advance(countsBetween(from_ns, to_ns, source.divider()));
        if (index == clk.cascade.low and underflowed) carried += 1;
        if (index == 0 and underflowed) timer.pending +%= 1;
    }
}

/// Counts of a PCLKB / `divider` clock between two virtual times. Clamped
/// to the counter's width; a boundary that long wraps the count anyway.
pub fn countsBetween(from_ns: u64, to_ns: u64, divider: u16) u16 {
    if (to_ns <= from_ns or divider == 0) return 0;
    const counts = countsAt(to_ns, divider) - countsAt(from_ns, divider);
    return @intCast(@min(counts, std.math.maxInt(u16)));
}

fn countsAt(at_ns: u64, divider: u16) u128 {
    return @as(u128, at_ns) * pclkb_hz / (timebase.ns_per_s * @as(u128, divider));
}

const test_agt = chip_root.periph.agt;

const sched = chip_root.periph.agt.clock.sched;

const test_cadence = chip_root.core.cadence;

/// One boundary of virtual time at the time base's default 1 GHz.
const boundary_ns: u64 = test_cadence.instructions;

fn started(counter: u16, mr1: u8) test_agt.Agt {
    var timer = test_agt.Agt.init();
    timer.channels[0].counter = counter;
    timer.channels[0].reload = 0xFFFF;
    timer.channels[0].mr1 = mr1;
    timer.channels[0].cr = test_agt.control.tstart;
    return timer;
}

/// The boundary the stepped model underflows channel 0 on.
fn steppedUnderflow(timer: *test_agt.Agt) u64 {
    var boundary: u64 = 1;
    while (boundary < 1000) : (boundary += 1) {
        timer.tick();
        if (timer.pending != 0) return boundary;
    }
    unreachable;
}

test "the step stands for 40.96 MHz of PCLKB" {
    try std.testing.expectEqual(@as(u64, 40_960_000), sched.pclkb_hz);
}

test "a queued underflow is due inside the boundary the step lands it on" {
    // Undivided, PCLKB/2 and PCLKB/8, from a count that spans boundaries.
    for ([_]u8{ 0x00, 0x30, 0x10 }) |mr1| {
        var timer = started(5000, mr1);
        const due = sched.dueAt(timer.channels[0], 0, 0).?;
        const landed = steppedUnderflow(&timer);
        try std.testing.expect(due > (landed - 1) * boundary_ns);
        try std.testing.expect(due <= landed * boundary_ns);
    }
}

test "a stopped or cascaded channel has nothing due" {
    var timer = started(100, 0x00);
    timer.channels[0].cr = 0;
    try std.testing.expectEqual(@as(?u64, null), sched.dueAt(timer.channels[0], 0, 0));
    timer = started(100, 0x50);
    timer.channels[1] = timer.channels[0];
    try std.testing.expectEqual(@as(?u64, null), sched.dueAt(timer.channels[1], 1, 0));
    // AGT0 cannot cascade, so the same byte counts undivided there.
    const undivided = chip_root.periph.agt.clock.underflowInNs(100, .pclkb, sched.pclkb_hz).?;
    try std.testing.expectEqual(@as(?u64, 2_000_000 + undivided), sched.dueAt(timer.channels[0], 0, 2_000_000));
}

test "a full boundary of virtual time counts exactly the old step" {
    for ([_]u8{ 0x00, 0x30, 0x10 }) |mr1| {
        var timed = started(60_000, mr1);
        var stepped = started(60_000, mr1);
        var at: u64 = 0;
        while (at < 20 * boundary_ns) : (at += boundary_ns) {
            sched.tickFor(&timed, at, at + boundary_ns);
            stepped.tick();
            try std.testing.expectEqual(stepped.channels[0].counter, timed.channels[0].counter);
        }
    }
}

test "a narrowed boundary counts its own stretch, and nothing is lost across them" {
    var timer = started(60_000, 0x00);
    // 25 boundaries of 2000 ns are one 50000 ns boundary: 2048 counts.
    var at: u64 = 0;
    while (at < boundary_ns) : (at += 2_000) {
        sched.tickFor(&timer, at, at + 2_000);
    }
    try std.testing.expectEqual(@as(u16, 60_000 - 2048), timer.channels[0].counter);
    try std.testing.expectEqual(@as(u16, 81), sched.countsBetween(0, 2_000, 1));
    try std.testing.expectEqual(@as(u16, 82), sched.countsBetween(2_000, 4_000, 1));
}

test "an AGT underflow fires at its virtual time" {
    var timer = started(999, 0x00);
    const due = sched.dueAt(timer.channels[0], 0, 0).?;
    // One ns-wide boundary at a time around the due time.
    var at: u64 = 0;
    while (at < due - 1) : (at += 1) {
        sched.tickFor(&timer, at, at + 1);
    }
    try std.testing.expectEqual(@as(u32, 0), timer.pending);
    sched.tickFor(&timer, due - 1, due);
    try std.testing.expectEqual(@as(u32, 1), timer.pending);
}

test "arm puts each running channel's underflow on the queue under its own id" {
    var queue = chip_root.periph.clocks.event_queue.EventQueue{};
    var timer = started(0x0100, 0);
    try sched.arm(&timer, &queue, 5_000);
    try std.testing.expectEqual(@as(usize, 1), queue.count);
    try std.testing.expectEqual(sched.dueAt(timer.channels[0], 0, 5_000), queue.next());
    try std.testing.expectEqual(sched.queueId(0), queue.items[0].id);
    // Re-arming replaces rather than stacks, and follows a rewritten counter.
    timer.channels[0].counter = 0x0010;
    try sched.arm(&timer, &queue, 6_000);
    try std.testing.expectEqual(@as(usize, 1), queue.count);
    try std.testing.expectEqual(sched.dueAt(timer.channels[0], 0, 6_000), queue.next());
    // A second running channel gets its own entry; a stopped one drops out.
    timer.channels[3] = timer.channels[0];
    try sched.arm(&timer, &queue, 6_000);
    try std.testing.expectEqual(@as(usize, 2), queue.count);
    timer.channels[0].cr = 0;
    timer.channels[3].cr = 0;
    try sched.arm(&timer, &queue, 7_000);
    try std.testing.expectEqual(@as(?u64, null), queue.next());
}

test "countsBetween guards reversed intervals and zero divider, and dueAt saturates" {
    try std.testing.expectEqual(@as(u16, 0), sched.countsBetween(2000, 1000, 1));
    try std.testing.expectEqual(@as(u16, 0), sched.countsBetween(1000, 2000, 0));
    const timer = started(100, 0);
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), sched.dueAt(timer.channels[0], 0, std.math.maxInt(u64)));
}
