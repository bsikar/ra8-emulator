//! A pull reader for RTOS events as a trace is produced.
//!
//! The session loop can copy new events at its boundaries. The bounded
//! trace never calls a subscriber or waits for one to consume an event.
const std = @import("std");

const test_step_hook = @import("../step_hook.zig");
const trace = @import("trace.zig");

pub const Cursor = struct {
    next_index: usize = 0,

    /// Copy newly recorded events into caller-owned storage, preserving order.
    pub fn read(self: *Cursor, source: *const trace.Trace, into: []trace.Event) []const trace.Event {
        const events = source.list();
        const start = @min(self.next_index, events.len);
        const count = @min(events.len - start, into.len);
        @memcpy(into[0..count], events[start..][0..count]);
        self.next_index += count;
        return into[0..count];
    }
};

const rtos = test_step_hook;
const test_Event = rtos.rtos.trace.Event;
const Kind = rtos.rtos.trace.Kind;
const test_Cursor = rtos.rtos.stream.Cursor;

test "cursor reads switches and ISR events incrementally in order" {
    var ev_trace = rtos.rtos.trace.Trace{};
    var cursor = test_Cursor{};
    var buffer: [2]test_Event = undefined;
    try std.testing.expectEqual(@as(usize, 0), cursor.read(&ev_trace, &buffer).len);

    ev_trace.store(0, 11, 0x2000_1000);
    ev_trace.exception(0, 12, .enter, 15);
    const first = cursor.read(&ev_trace, &buffer);
    try std.testing.expectEqual(@as(usize, 2), first.len);
    try std.testing.expectEqual(Kind.switch_to, first[0].kind);
    try std.testing.expectEqual(@as(u64, 11), first[0].when);
    try std.testing.expectEqual(Kind.enter, first[1].kind);
    try std.testing.expectEqual(@as(u64, 12), first[1].when);
    try std.testing.expectEqual(@as(u16, 15), first[1].exception);

    ev_trace.exception(0, 17, .leave, 15);
    const last = cursor.read(&ev_trace, &buffer);
    try std.testing.expectEqual(@as(usize, 1), last.len);
    try std.testing.expectEqual(Kind.leave, last[0].kind);
    try std.testing.expectEqual(@as(u64, 17), last[0].when);
    try std.testing.expectEqual(@as(usize, 0), cursor.read(&ev_trace, &buffer).len);
}

test "a small read buffer leaves later events available" {
    var ev_trace = rtos.rtos.trace.Trace{};
    ev_trace.store(0, 1, 0x2000_1000);
    ev_trace.exception(0, 2, .enter, 15);
    var cursor = test_Cursor{};
    var buffer: [1]test_Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), cursor.read(&ev_trace, &buffer).len);
    const later = cursor.read(&ev_trace, &buffer);
    try std.testing.expectEqual(Kind.enter, later[0].kind);
    try std.testing.expectEqual(@as(u64, 2), later[0].when);
}
