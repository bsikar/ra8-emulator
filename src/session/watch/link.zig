//! `--watch` fed through the debugger's stop machine.
//!
//! src/session/stop_machine.zig owns the watch table the command layer and
//! the GDB stub stop on. `--watch` puts its window in that same table, so
//! the flag and an interactive watch decide what a matching store is the
//! same way.
//!
//! The flag never stops a run. An interactive watch halts on the hit; this
//! one takes the hit as a store to record, clears it, and lets the run go
//! on, so the report keeps every store it always kept.
const std = @import("std");

const stop_machine = @import("../stop_machine.zig");
const watch_table = @import("table.zig");
const watchpoint = @import("../watchpoint.zig");

/// The watched place, the machine that matches stores against it, and the
/// table entry that names it.
pub const Link = struct {
    machine: stop_machine.Machine = .{},
    id: watch_table.Id = 0,
    watched: *watchpoint.Watched,

    /// Hand the machine one store. A store the table matches is recorded
    /// with the pc and lr it was made from, and the stop it would cause is
    /// dropped, because the flag records rather than halts.
    pub fn store(self: *Link, pc: u32, lr: u32, address: u32, width: u8, value: u32) void {
        const collected = self.machine.onAccess(address, width, .write, value);
        if (collected == 0) return;
        self.machine.dropLast(collected);
        self.watched.record(pc, lr, address, width, value);
    }

    /// The table's own count of matching stores.
    pub fn seen(self: *const Link) u32 {
        const entry = self.machine.watches.get(self.id) orelse return 0;
        return entry.seen;
    }
};

/// Put `watched`'s window in a fresh machine's watch table and set it
/// running. The window is the four bytes the flag has always watched.
pub fn link(watched: *watchpoint.Watched) watch_table.Error!Link {
    var made = Link{ .watched = watched };
    const window = try watch_table.Watch.span(watched.address, watchpoint.limits.window, .write);
    made.id = try made.machine.addWatch(window);
    made.machine.begin();
    return made;
}

const test_self = @This();

const watch_link = test_self;

test "a store in the window is recorded with its pc and lr" {
    var watched = watchpoint.Watched{ .address = 0x2200_0040 };
    var made = try watch_link.link(&watched);
    made.store(0x0200_0100, 0x0200_0201, 0x2200_0040, 4, 7);
    try std.testing.expectEqual(@as(usize, 1), watched.seen);
    const one = watched.opening()[0];
    try std.testing.expectEqual(@as(u32, 0x0200_0100), one.pc);
    try std.testing.expectEqual(@as(u32, 0x0200_0201), one.lr);
    try std.testing.expectEqual(@as(u32, 7), one.value);
    try std.testing.expectEqual(@as(u32, 1), made.seen());
}

test "a matching store leaves the machine running" {
    var watched = watchpoint.Watched{ .address = 0x2200_0040 };
    var made = try watch_link.link(&watched);
    made.store(0x0200_0100, 0, 0x2200_0042, 2, 0xBEEF);
    try std.testing.expectEqual(@as(usize, 0), made.machine.arrivals().len);
    const event = stop_machine.Event{ .pc = 0x0200_0104, .size = 2, .sp = 0 };
    try std.testing.expect(made.machine.onInstruction(event) == null);
}

test "a store outside the window is not recorded" {
    var watched = watchpoint.Watched{ .address = 0x2200_0040 };
    var made = try watch_link.link(&watched);
    made.store(0x0200_0100, 0, 0x2200_0044, 4, 1);
    made.store(0x0200_0100, 0, 0x2200_003C, 2, 1);
    try std.testing.expectEqual(@as(usize, 0), watched.seen);
    try std.testing.expectEqual(@as(u32, 0), made.seen());
}

test "every store in a loop is counted, not only the first" {
    var watched = watchpoint.Watched{ .address = 0x2200_0040 };
    var made = try watch_link.link(&watched);
    for (0..20) |n| {
        made.store(0x0200_0100, 0, 0x2200_0040, 4, @intCast(n));
    }
    try std.testing.expectEqual(@as(usize, 20), watched.seen);
    try std.testing.expectEqual(@as(u32, 20), made.seen());
}

test "linking a watch address at the top of memory saturates without crashing" {
    var watched = watchpoint.Watched{ .address = 0xFFFF_FFFE };
    const made = try watch_link.link(&watched);
    const entry = made.machine.watches.get(made.id).?;
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFE), entry.first);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), entry.last);
}
