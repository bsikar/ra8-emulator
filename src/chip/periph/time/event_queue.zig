//! What is due at a virtual time (RA8EMU-179, slice RA8EMU-511).
//!
//! A timed block puts the virtual nanosecond its next event falls on here,
//! under an id of its own, and takes it back once the time base has reached
//! it. The queue is a short sorted array: a board has a few dozen timers at
//! most, and a fixed array needs no allocator at the chunk boundary. Two
//! events at the same time come out in the order they were scheduled, so a
//! run is the same every time.
const std = @import("std");

pub const capacity: usize = 32;

pub const Event = struct {
    at_ns: u64,
    id: u16,
    seq: u32,
};

pub const Error = error{QueueFull};

pub const EventQueue = struct {
    items: [capacity]Event = undefined,
    count: usize = 0,
    next_seq: u32 = 0,

    pub fn schedule(self: *EventQueue, at_ns: u64, id: u16) Error!void {
        if (self.count == capacity) return Error.QueueFull;
        const event = Event{ .at_ns = at_ns, .id = id, .seq = self.next_seq };
        self.next_seq +%= 1;
        var slot = self.count;
        while (slot > 0 and self.items[slot - 1].at_ns > at_ns) : (slot -= 1) {
            self.items[slot] = self.items[slot - 1];
        }
        self.items[slot] = event;
        self.count += 1;
    }

    /// The earliest time anything is due, if anything is.
    pub fn next(self: *const EventQueue) ?u64 {
        if (self.count == 0) return null;
        return self.items[0].at_ns;
    }

    /// The earliest event due at or before `now_ns`, taken off the queue.
    pub fn popDue(self: *EventQueue, now_ns: u64) ?Event {
        if (self.count == 0 or self.items[0].at_ns > now_ns) return null;
        const first = self.items[0];
        self.removeAt(0);
        return first;
    }

    /// Drop every event under `id`, as a timer that stops or re-arms does.
    pub fn cancel(self: *EventQueue, id: u16) usize {
        var dropped: usize = 0;
        var index: usize = 0;
        while (index < self.count) {
            if (self.items[index].id == id) {
                self.removeAt(index);
                dropped += 1;
            } else {
                index += 1;
            }
        }
        return dropped;
    }

    fn removeAt(self: *EventQueue, index: usize) void {
        var at = index;
        while (at + 1 < self.count) : (at += 1) {
            self.items[at] = self.items[at + 1];
        }
        self.count -= 1;
    }
};

const queue = @This();

test "events come out in time order, and only once due" {
    var q = queue.EventQueue{};
    try q.schedule(300, 3);
    try q.schedule(100, 1);
    try q.schedule(200, 2);
    try std.testing.expectEqual(@as(?u64, 100), q.next());
    try std.testing.expect(q.popDue(99) == null);
    try std.testing.expectEqual(@as(u16, 1), q.popDue(250).?.id);
    try std.testing.expectEqual(@as(u16, 2), q.popDue(250).?.id);
    try std.testing.expect(q.popDue(250) == null);
    try std.testing.expectEqual(@as(u16, 3), q.popDue(300).?.id);
    try std.testing.expect(q.next() == null);
}

test "events at the same time come out in the order they were scheduled" {
    var q = queue.EventQueue{};
    try q.schedule(50, 7);
    try q.schedule(50, 4);
    try q.schedule(50, 9);
    try std.testing.expectEqual(@as(u16, 7), q.popDue(50).?.id);
    try std.testing.expectEqual(@as(u16, 4), q.popDue(50).?.id);
    try std.testing.expectEqual(@as(u16, 9), q.popDue(50).?.id);
}

test "cancel drops every event under an id" {
    var q = queue.EventQueue{};
    try q.schedule(10, 1);
    try q.schedule(20, 2);
    try q.schedule(30, 1);
    try std.testing.expectEqual(@as(usize, 2), q.cancel(1));
    try std.testing.expectEqual(@as(u16, 2), q.popDue(100).?.id);
    try std.testing.expect(q.popDue(100) == null);
}

test "a full queue refuses rather than dropping an event" {
    var q = queue.EventQueue{};
    for (0..queue.capacity) |i| {
        try q.schedule(i, @intCast(i));
    }
    try std.testing.expectError(error.QueueFull, q.schedule(0, 99));
    try std.testing.expectEqual(@as(u16, 0), q.popDue(0).?.id);
}
