//! When the RTC next needs a boundary on the virtual time base (RA8EMU-182,
//! slice 3).
//!
//! A virtual-time RTC owes its seconds at whole-second edges of the virtual
//! nanoseconds it has run. The alarm compare and the periodic event are both
//! evaluated when a second lands, so the clock queues the next second edge
//! whenever either is enabled, and the boundary that closes on it evaluates
//! the alarm at the virtual time it matched. Queuing the edge rather than
//! working out how many seconds away the match is keeps this one division
//! per boundary; a far alarm costs one event a second, which idle
//! fast-forward (RA8EMU-185) skips through. A geared clock and a stopped one
//! queue nothing, which is what keeps the corpus unchanged.
const std = @import("std");

const event_queue = @import("../time/event_queue.zig");
const rtc = @import("rtc.zig");
const rtc_pace = @import("pace.zig");

const chip_root = @import("../../root.zig");

/// The queue id the RTC's second edge is scheduled under.
pub const queue_id: u16 = 0x0C00;

/// The virtual ns of the clock's next second edge, from `now_ns`, or null
/// when nothing would be evaluated there.
pub fn dueAt(unit: *const rtc.Rtc, now_ns: u64) ?u64 {
    if (unit.pace.mode != .virtual or !unit.running()) return null;
    if (!unit.armed() and unit.reg[rtc.off.rcr1] & rtc.control.pie == 0) return null;
    const into = unit.pace.run_ns % rtc_pace.ns_per_second;
    return std.math.add(u64, now_ns, rtc_pace.ns_per_second - into) catch null;
}

/// Replace whatever second edge the clock had queued. Called at every
/// boundary, so a clock firmware stopped, restarted or re-armed picks the
/// right edge without hooking the register writes.
pub fn arm(unit: *const rtc.Rtc, queue: *event_queue.EventQueue, now_ns: u64) event_queue.Error!void {
    _ = queue.cancel(queue_id);
    const at = dueAt(unit, now_ns) orelse return;
    try queue.schedule(at, queue_id);
}

const test_rtc = chip_root.periph.rtc;

const sched = test_rtc.sched;

const test_EventQueue = chip_root.periph.clocks.event_queue.EventQueue;

fn write8(unit: *test_rtc.Rtc, offset: u32, value: u8) void {
    unit.write(test_rtc.win_base + offset, 1, value);
}

fn started(mode: test_rtc.pace.Mode, rcr1: u8) test_rtc.Rtc {
    var unit = test_rtc.Rtc.init();
    unit.pace.mode = mode;
    write8(&unit, test_rtc.off.rcr1, rcr1);
    write8(&unit, test_rtc.off.rcr2, 0x01);
    return unit;
}

test "a virtual clock with its periodic event on queues the next second edge" {
    var unit = started(.virtual, test_rtc.control.pie);
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), sched.dueAt(&unit, 0));
    unit.tickFor(250_000_000);
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), sched.dueAt(&unit, 250_000_000));
}

test "the edge after a whole second is a full second out" {
    var unit = started(.virtual, test_rtc.control.pie);
    unit.tickFor(1_000_000_000);
    try std.testing.expectEqual(@as(?u64, 2_000_000_000), sched.dueAt(&unit, 1_000_000_000));
}

test "an armed alarm queues the edge with no periodic event" {
    var unit = started(.virtual, test_rtc.control.aie);
    try std.testing.expectEqual(@as(?u64, null), sched.dueAt(&unit, 0));
    write8(&unit, test_rtc.off.secar, 0x85);
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), sched.dueAt(&unit, 0));
}

test "a geared, stopped or idle clock queues nothing" {
    var geared = started(.boundary, test_rtc.control.pie);
    try std.testing.expectEqual(@as(?u64, null), sched.dueAt(&geared, 0));
    var stopped = test_rtc.Rtc.init();
    stopped.pace.mode = .virtual;
    write8(&stopped, test_rtc.off.rcr1, test_rtc.control.pie);
    try std.testing.expectEqual(@as(?u64, null), sched.dueAt(&stopped, 0));
    var idle = started(.virtual, 0);
    try std.testing.expectEqual(@as(?u64, null), sched.dueAt(&idle, 0));
}

test "arm keeps one edge on the queue and drops it when nothing is due" {
    var queue = test_EventQueue{};
    var unit = started(.virtual, test_rtc.control.pie);
    try sched.arm(&unit, &queue, 0);
    try sched.arm(&unit, &queue, 0);
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), queue.next());
    try std.testing.expectEqual(@as(usize, 1), queue.cancel(sched.queue_id));
    try sched.arm(&unit, &queue, 0);
    write8(&unit, test_rtc.off.rcr2, 0);
    try sched.arm(&unit, &queue, 0);
    try std.testing.expectEqual(@as(?u64, null), queue.next());
}

test "a second-edge boundary raises the alarm at the virtual second it matched" {
    var unit = started(.virtual, test_rtc.control.aie);
    write8(&unit, test_rtc.off.secar, 0x82);
    unit.tickFor(1_000_000_000);
    try std.testing.expectEqual(@as(u32, 0), unit.alarms);
    unit.tickFor(999_999_999);
    try std.testing.expectEqual(@as(u32, 0), unit.alarms);
    unit.tickFor(1);
    try std.testing.expectEqual(@as(u32, 1), unit.alarms);
}

test "dueAt returns null instead of overflowing near max u64 nanoseconds" {
    const unit = started(.virtual, test_rtc.control.pie);
    try std.testing.expectEqual(@as(?u64, null), sched.dueAt(&unit, std.math.maxInt(u64) - 10));
}
