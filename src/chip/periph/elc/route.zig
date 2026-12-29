//! The ELC routing table: the ELSR slots, and what actually reaches one.
//!
//! ELSR[n] holds the source event that peripheral slot n takes (ELS, 10 bits).
//! The slot itself is fixed silicon: which destination peripheral sits behind
//! slot n is HUM Table 19.2, and that table is not in this tree, so a
//! conducted event stops at the slot here and the slot counts it. What this
//! file does model is the part a firmware can get wrong: whether an event
//! reaches a slot at all, how many slots take the same source, and whether
//! ELCR.ELCON was set at the moment it arrived.
//!
//! Several slots may link the same event, so a lookup answers the whole set
//! rather than the first match: a firmware that starts two peripherals off
//! one timer event is doing the ordinary thing, and answering only the first
//! would silently drop the second.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

/// ELSR0..ELSR52 (FSP R_ELC_Type, ra8_hal/elc.zig ra8_elc_elsr_count).
pub const slots: usize = 53;

/// ELSR.ELS [9:0]: the source event a slot listens for.
const els_mask: u16 = 0x03FF;

/// The slots that take one event. Bounded by the table, because nothing stops
/// a firmware from pointing every slot at the same source.
pub const Takers = Bounded(u8, slots);

/// Detailed conduction result carrying both arrival status and matched ELSR indices.
pub const Offer = struct {
    arrival: Arrival,
    slots: Takers = .{},
};

/// What happened to one event offered to the table.
pub const Arrival = enum {
    /// No slot links this event. The ordinary case: most events are nobody's
    /// ELC source.
    unrouted,
    /// At least one slot took it and the block was on.
    conducted,
    /// A slot links it, but ELCR.ELCON is clear, so nothing conducted. This
    /// is the quiet failure: the link reads back exactly as it would working.
    blocked,
};

pub const Table = struct {
    els: [slots]u16 = @splat(0),
    /// Events that reached each slot.
    arrivals: [slots]u32 = @splat(0),
    /// Events offered to the table at all.
    offered: u32 = 0,
    /// Offered events no slot links.
    unrouted: u32 = 0,
    /// Slot arrivals, counted across slots: one event taken by two slots is
    /// two here and one conduction.
    delivered: u32 = 0,
    /// Events a slot links that arrived with the block switched off.
    blocked: u32 = 0,

    pub fn latch(self: *Table, index: usize, value: u16) void {
        if (index < slots) self.els[index] = value;
    }

    pub fn source(self: *const Table, index: usize) u16 {
        return if (index < slots) self.els[index] & els_mask else 0;
    }

    /// How many slots have a source programmed.
    pub fn programmed(self: *const Table) u32 {
        var total: u32 = 0;
        for (self.els) |slot| {
            if (slot & els_mask != 0) total += 1;
        }
        return total;
    }

    /// Every slot linked to `event`. Event 0 is "link disabled", so it never
    /// matches, however many slots hold zero.
    fn takers(self: *const Table, event: u16) Takers {
        var found = Takers{};
        if (event == 0) return found;
        for (self.els, 0..) |slot, index| {
            if (slot & els_mask == event) found.append(@intCast(index)) catch break;
        }
        return found;
    }

    /// The first slot linked to `event`, for a caller that only needs to know
    /// whether anything is listening.
    pub fn firstTaker(self: *const Table, event: u16) ?usize {
        const found = self.takers(event);
        return if (found.len == 0) null else found.get(0);
    }

    /// Offer one event to the table. `enabled` is ELCR.ELCON, read at the
    /// moment the event arrives rather than when the link was programmed,
    /// because that is when silicon looks at it.
    pub fn offer(self: *Table, event: u16, enabled: bool) Arrival {
        return self.offerDetailed(event, enabled).arrival;
    }

    pub fn offerDetailed(self: *Table, event: u16, enabled: bool) Offer {
        self.offered +%= 1;
        const found = self.takers(event);
        if (found.len == 0) {
            self.unrouted +%= 1;
            return .{ .arrival = .unrouted };
        }
        if (!enabled) {
            self.blocked +%= 1;
            return .{ .arrival = .blocked };
        }
        for (found.constSlice()) |index| {
            self.arrivals[index] +%= 1;
            self.delivered +%= 1;
        }
        return .{ .arrival = .conducted, .slots = found };
    }

    /// How many events reached one slot.
    pub fn arrivalsAt(self: *const Table, index: usize) u32 {
        return if (index < slots) self.arrivals[index] else 0;
    }

    /// How many slots took at least one event.
    pub fn busySlots(self: *const Table) u32 {
        var total: u32 = 0;
        for (self.arrivals) |count| {
            if (count != 0) total += 1;
        }
        return total;
    }

    pub fn quiet(self: *const Table) bool {
        return self.programmed() == 0 and self.delivered == 0 and self.blocked == 0;
    }
};

const route = @This();

fn linked(pairs: []const struct { usize, u16 }) route.Table {
    var table = route.Table{};
    for (pairs) |pair| {
        table.latch(pair[0], pair[1]);
    }
    return table;
}

test "a fresh table is quiet, links nothing and takes nothing" {
    var table = route.Table{};
    try std.testing.expect(table.quiet());
    try std.testing.expectEqual(@as(u32, 0), table.programmed());
    try std.testing.expectEqual(@as(?usize, null), table.firstTaker(0x120));
}

test "a latched slot reports its source through the ELS mask" {
    var table = route.Table{};
    table.latch(7, 0xFC23);
    try std.testing.expectEqual(@as(u16, 0x023), table.source(7));
    try std.testing.expectEqual(@as(u32, 1), table.programmed());
    try std.testing.expect(!table.quiet());
}

test "a slot index past the table is dropped rather than wrapping" {
    var table = route.Table{};
    table.latch(route.slots, 0x123);
    try std.testing.expectEqual(@as(u32, 0), table.programmed());
    try std.testing.expectEqual(@as(u16, 0), table.source(route.slots));
    try std.testing.expectEqual(@as(u32, 0), table.arrivalsAt(route.slots));
}

test "event zero is link disabled, so slots holding zero take nothing" {
    var table = route.Table{};
    try std.testing.expectEqual(@as(usize, 0), table.takers(0).len);
    try std.testing.expectEqual(route.Arrival.unrouted, table.offer(0, true));
    try std.testing.expectEqual(@as(u32, 0), table.delivered);
}

test "an offered event no slot links is unrouted" {
    var table = linked(&.{.{ 3, 0x120 }});
    try std.testing.expectEqual(route.Arrival.unrouted, table.offer(0x121, true));
    try std.testing.expectEqual(@as(u32, 1), table.offered);
    try std.testing.expectEqual(@as(u32, 1), table.unrouted);
    try std.testing.expectEqual(@as(u32, 0), table.arrivalsAt(3));
}

test "an offered event a slot links arrives at that slot" {
    var table = linked(&.{.{ 3, 0x120 }});
    try std.testing.expectEqual(route.Arrival.conducted, table.offer(0x120, true));
    try std.testing.expectEqual(@as(u32, 1), table.arrivalsAt(3));
    try std.testing.expectEqual(@as(u32, 1), table.delivered);
    try std.testing.expectEqual(@as(u32, 0), table.unrouted);
}

test "two slots on one source both take it, and the event conducts once" {
    var table = linked(&.{ .{ 3, 0x120 }, .{ 40, 0x120 } });
    try std.testing.expectEqual(route.Arrival.conducted, table.offer(0x120, true));
    try std.testing.expectEqual(@as(u32, 1), table.arrivalsAt(3));
    try std.testing.expectEqual(@as(u32, 1), table.arrivalsAt(40));
    try std.testing.expectEqual(@as(u32, 2), table.delivered);
    try std.testing.expectEqual(@as(u32, 1), table.offered);
    try std.testing.expectEqual(@as(u32, 2), table.busySlots());
}

test "takers answers the whole set, firstTaker only the lowest slot" {
    var table = linked(&.{ .{ 40, 0x120 }, .{ 3, 0x120 }, .{ 9, 0x121 } });
    const found = table.takers(0x120);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqual(@as(u8, 3), found.get(0));
    try std.testing.expectEqual(@as(u8, 40), found.get(1));
    try std.testing.expectEqual(@as(?usize, 3), table.firstTaker(0x120));
}

test "a linked event offered with the block off is blocked, not delivered" {
    var table = linked(&.{.{ 3, 0x120 }});
    try std.testing.expectEqual(route.Arrival.blocked, table.offer(0x120, false));
    try std.testing.expectEqual(@as(u32, 1), table.blocked);
    try std.testing.expectEqual(@as(u32, 0), table.delivered);
    try std.testing.expectEqual(@as(u32, 0), table.arrivalsAt(3));
    try std.testing.expect(!table.quiet());
}

test "an unrouted event with the block off is unrouted, not blocked" {
    var table = linked(&.{.{ 3, 0x120 }});
    try std.testing.expectEqual(route.Arrival.unrouted, table.offer(0x121, false));
    try std.testing.expectEqual(@as(u32, 0), table.blocked);
    try std.testing.expectEqual(@as(u32, 1), table.unrouted);
}

test "unlinking a slot stops it taking the source it used to" {
    var table = linked(&.{.{ 3, 0x120 }});
    _ = table.offer(0x120, true);
    table.latch(3, 0);
    try std.testing.expectEqual(route.Arrival.unrouted, table.offer(0x120, true));
    try std.testing.expectEqual(@as(u32, 1), table.arrivalsAt(3));
    try std.testing.expectEqual(@as(u32, 0), table.programmed());
}

test "arrivals accumulate per slot across offers" {
    var table = linked(&.{ .{ 0, 0x080 }, .{ 52, 0x081 } });
    _ = table.offer(0x080, true);
    _ = table.offer(0x080, true);
    _ = table.offer(0x081, true);
    try std.testing.expectEqual(@as(u32, 2), table.arrivalsAt(0));
    try std.testing.expectEqual(@as(u32, 1), table.arrivalsAt(52));
    try std.testing.expectEqual(@as(u32, 3), table.delivered);
    try std.testing.expectEqual(@as(u32, 2), table.busySlots());
}

test "the last slot is reachable, so the table is 53 wide and not 52" {
    var table = route.Table{};
    table.latch(route.slots - 1, 0x0CC);
    try std.testing.expectEqual(route.Arrival.conducted, table.offer(0x0CC, true));
    try std.testing.expectEqual(@as(u32, 1), table.arrivalsAt(route.slots - 1));
}

test "every slot may take the same source without overflowing the set" {
    var table = route.Table{};
    for (0..route.slots) |index| {
        table.latch(index, 0x0CC);
    }
    try std.testing.expectEqual(@as(usize, route.slots), table.takers(0x0CC).len);
    try std.testing.expectEqual(route.Arrival.conducted, table.offer(0x0CC, true));
    try std.testing.expectEqual(@as(u32, route.slots), table.delivered);
}

test "a table that only ever saw unrouted events stays quiet" {
    var table = route.Table{};
    _ = table.offer(0x120, true);
    try std.testing.expect(table.quiet());
}
