//! The board's virtual time in a snapshot (RA8EMU-661): the time base
//! (base_ns, cycles, retired, hz) and the event queue's live events with
//! its next sequence number, so a restored board fires the same events in
//! the same order at the same virtual nanosecond.
//!
//! Host pacing and the soak watch are run options, not board state: they
//! stay as the run that loads the snapshot configured them.
const std = @import("std");

const clocks = @import("../periph/clocks.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

const chip_root = @import("../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

const Event = clocks.event_queue.Event;

pub const Error = file.Error || fields.Error || error{Missing};

pub fn save(time: *const clocks.Time, writer: *std.Io.Writer) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(time, &counter.writer);
    try file.writeSectionHeader(writer, .time, counter.fullCount());
    try body(time, writer);
}

fn body(time: *const clocks.Time, writer: *std.Io.Writer) !void {
    try fields.write(writer, time.base);
    try fields.write(writer, time.queue.next_seq);
    // Only the live events: the rest of the array is undefined.
    const live = time.queue.items[0..time.queue.count];
    try fields.write(writer, @as(u8, @intCast(live.len)));
    for (live) |event| {
        try fields.write(writer, event);
    }
}

/// Restores the time section of a whole snapshot file. On any error `time`
/// is left exactly as it was.
pub fn load(time: *clocks.Time, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .time) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var next = time.*;
    next.base = try fields.read(@TypeOf(next.base), &cursor);
    next.queue.next_seq = try fields.read(u32, &cursor);
    const count = try fields.read(u8, &cursor);
    if (count > next.queue.items.len) return Error.BadValue;
    for (next.queue.items[0..count]) |*event| {
        event.* = try fields.read(Event, &cursor);
    }
    next.queue.count = count;
    if (!cursor.done()) return Error.BadValue;
    try ordered(next.queue.items[0..count]);
    time.* = next;
}

/// The queue keeps its events sorted by time; a file that is not would
/// fire them out of order, so it is refused rather than trusted.
fn ordered(events: []const Event) Error!void {
    if (events.len < 2) return;
    for (events[1..], events[0 .. events.len - 1]) |event, before| {
        if (event.at_ns < before.at_ns) return Error.BadValue;
    }
}

const test_file = ra8_snapshot.file;

const snap = @This();

const test_clocks = chip_root.periph.clocks;

fn running() !test_clocks.Time {
    var time: test_clocks.Time = .{};
    time.base.setRate(200_000_000);
    time.base.advance(1_000);
    try time.queue.schedule(9_000, 3);
    try time.queue.schedule(7_000, 1);
    try time.queue.schedule(9_000, 2);
    try time.queue.schedule(30_000, 4);
    _ = time.queue.popDue(time.base.now() + 7_000);
    return time;
}

fn snapshot(time: *const test_clocks.Time, list: *std.Io.Writer.Allocating) !void {
    try test_file.writeHeader(&list.writer);
    try snap.save(time, &list.writer);
}

fn drain(time: *test_clocks.Time, out: *[8]u16) usize {
    var n: usize = 0;
    while (time.queue.popDue(std.math.maxInt(u64))) |event| : (n += 1) {
        out[n] = event.id;
    }
    return n;
}

test "time and pending events restore and fire in the same order" {
    var first = try running();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try snapshot(&first, &list);
    var second: test_clocks.Time = .{};
    try snap.load(&second, list.written());
    try std.testing.expectEqual(first.base.now(), second.base.now());
    try std.testing.expectEqualDeep(first.base, second.base);
    // New events after the restore get the same sequence numbers too.
    try first.queue.schedule(9_000, 5);
    try second.queue.schedule(9_000, 5);
    var want: [8]u16 = undefined;
    var got: [8]u16 = undefined;
    const n = drain(&first, &want);
    try std.testing.expectEqual(n, drain(&second, &got));
    try std.testing.expectEqualSlices(u16, &.{ 3, 2, 5, 4 }, want[0..n]);
    try std.testing.expectEqualSlices(u16, want[0..n], got[0..n]);
}

test "a count past capacity or an unsorted queue is refused and nothing changes" {
    var first = try running();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try snapshot(&first, &list);
    var target: test_clocks.Time = .{};
    target.base.advance(5);
    // The count byte sits after the header, the time base and next_seq.
    const count_at = test_file.magic.len + 4 + 12 + 4 * 8 + 4;
    try std.testing.expectEqual(@as(u8, 3), list.written()[count_at]);
    list.written()[count_at] = 200;
    try std.testing.expectError(error.BadValue, snap.load(&target, list.written()));
    list.written()[count_at] = 3;
    // Swap the first event's time with the last's.
    const first_event = count_at + 1;
    const last_event = first_event + 2 * 14;
    var a: [8]u8 = list.written()[first_event..][0..8].*;
    @memcpy(list.written()[first_event..][0..8], list.written()[last_event..][0..8]);
    @memcpy(list.written()[last_event..][0..8], &a);
    try std.testing.expectError(error.BadValue, snap.load(&target, list.written()));
    try std.testing.expectEqual(@as(u64, 5), target.base.cycles);
    try std.testing.expectEqual(@as(usize, 0), target.queue.count);
}

test "a file without a time section is Missing" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try test_file.writeHeader(&list.writer);
    var target: test_clocks.Time = .{};
    try std.testing.expectError(error.Missing, snap.load(&target, list.written()));
}
