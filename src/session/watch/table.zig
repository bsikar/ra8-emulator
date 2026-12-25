//! Every watchpoint a debugging session holds, in one table.
//!
//! `--watch` records the stores that land in one word and never stops the
//! run. A debugger wants the other thing: stop when this range is read,
//! written, or either, so the person driving it can look at who did it
//! while it is still on the stack. This table answers "does this access
//! stop the run" and knows nothing about the engine; the stop machine asks
//! it from whatever hook sees the access.
const std = @import("std");

pub const limits = struct {
    /// How many watchpoints one session may hold. The M85's DWT has four
    /// comparators; a software table is not bound by that, but a fixed size
    /// keeps it free of an allocator.
    pub const capacity: usize = 32;
};

pub const Error = error{ TableFull, NoSuchWatch, EmptyRange };

/// The handle a caller keeps to remove one entry. Never reused in a session.
pub const Id = u32;

/// Which accesses a watchpoint stops on.
pub const Kind = enum {
    read,
    write,
    access,

    /// Whether an access of kind `seen` is one this watch stops on.
    pub fn covers(self: Kind, seen: Access) bool {
        return switch (self) {
            .read => seen == .read,
            .write => seen == .write,
            .access => true,
        };
    }
};

/// What actually happened on the bus. A watch kind can cover both; an
/// access is always one or the other.
/// The DWT's access kinds, so a watch and a comparator agree on them.
pub const Access = @import("ra8_chip").periph.dwt.Access;

/// One watched range, inclusive of `first` and `last`.
pub const Watch = struct {
    first: u32,
    last: u32,
    kind: Kind,
    /// Accesses that matched, counted whether or not they stopped the run.
    seen: u32 = 0,

    /// A range of `length` bytes starting at `address`.
    pub fn span(address: u32, length: u32, kind: Kind) Error!Watch {
        if (length == 0) return Error.EmptyRange;
        return .{ .first = address, .last = address +| (length - 1), .kind = kind };
    }

    /// Whether an access of `width` bytes at `address` touches the range.
    pub fn overlaps(self: Watch, address: u32, width: u8) bool {
        const end = address +| (@max(width, 1) - 1);
        return address <= self.last and end >= self.first;
    }
};

pub const Slot = struct {
    id: Id,
    watch: Watch,
    enabled: bool = true,
};

/// The watch that ended a run, and the access that tripped it.
pub const Hit = struct {
    id: Id,
    address: u32,
    width: u8,
    access: Access,
};

pub const Table = struct {
    slots: [limits.capacity]Slot = undefined,
    len: usize = 0,
    next_id: Id = 1,

    /// Add a watch and hand back its id.
    pub fn add(self: *Table, watch: Watch) Error!Id {
        if (self.len == limits.capacity) return Error.TableFull;
        var id = self.next_id;
        while (id == 0 or self.indexOf(id) != null) {
            id +%= 1;
        }
        self.next_id = id +% 1;
        if (self.next_id == 0) self.next_id = 1;
        self.slots[self.len] = .{ .id = id, .watch = watch };
        self.len += 1;
        return id;
    }

    /// Take a watch out, keeping the rest in the order they were set.
    pub fn remove(self: *Table, id: Id) Error!void {
        const index = self.indexOf(id) orelse return Error.NoSuchWatch;
        var at = index;
        while (at + 1 < self.len) : (at += 1) {
            self.slots[at] = self.slots[at + 1];
        }
        self.len -= 1;
    }

    /// Stop matching a watch without forgetting it or its count.
    pub fn setEnabled(self: *Table, id: Id, enabled: bool) Error!void {
        const index = self.indexOf(id) orelse return Error.NoSuchWatch;
        self.slots[index].enabled = enabled;
    }

    /// The entry with this id, for a report that wants its count.
    pub fn get(self: *const Table, id: Id) ?Watch {
        const index = self.indexOf(id) orelse return null;
        return self.slots[index].watch;
    }

    /// Count the access against every enabled watch it matches and say
    /// which one, the first set, stops the run.
    pub fn hit(self: *Table, address: u32, width: u8, access: Access) ?Hit {
        var found: [1]Hit = undefined;
        return if (self.collect(address, width, access, &found) > 0) found[0] else null;
    }

    /// Count the access against every enabled watch it matches and collect
    /// them all, in table order, appending into `into`. Returns how many
    /// were collected; one access can match every watch in the table, so
    /// `into` should hold `limits.capacity` hits.
    pub fn collect(self: *Table, address: u32, width: u8, access: Access, into: []Hit) usize {
        var found: usize = 0;
        for (self.slots[0..self.len]) |*slot| {
            if (!slot.enabled) continue;
            if (!slot.watch.kind.covers(access)) continue;
            if (!slot.watch.overlaps(address, width)) continue;
            slot.watch.seen +|= 1;
            if (found < into.len) {
                into[found] = .{ .id = slot.id, .address = address, .width = width, .access = access };
                found += 1;
            }
        }
        return found;
    }

    /// Every watch in the order it was set.
    pub fn entries(self: *const Table) []const Slot {
        return self.slots[0..self.len];
    }

    fn indexOf(self: *const Table, id: Id) ?usize {
        for (self.slots[0..self.len], 0..) |slot, index| {
            if (slot.id == id) return index;
        }
        return null;
    }
};

comptime {
    std.debug.assert(limits.capacity > 0);
}

const test_self = @This();

const watch_table = test_self;
const test_Watch = watch_table.Watch;

test "an empty range is refused" {
    try std.testing.expectError(error.EmptyRange, test_Watch.span(0x2000_0000, 0, .write));
}

test "a write watch stops on a write and ignores a read" {
    var table = watch_table.Table{};
    const id = try table.add(try test_Watch.span(0x2000_0010, 4, .write));
    try std.testing.expectEqual(@as(?watch_table.Hit, null), table.hit(0x2000_0010, 4, .read));
    const got = table.hit(0x2000_0012, 1, .write).?;
    try std.testing.expectEqual(id, got.id);
    try std.testing.expectEqual(@as(u32, 0x2000_0012), got.address);
}

test "a read watch stops on a read and ignores a write" {
    var table = watch_table.Table{};
    _ = try table.add(try test_Watch.span(0x2000_0010, 4, .read));
    try std.testing.expectEqual(@as(?watch_table.Hit, null), table.hit(0x2000_0010, 4, .write));
    try std.testing.expect(table.hit(0x2000_0010, 4, .read) != null);
}

test "an access watch stops on either" {
    var table = watch_table.Table{};
    _ = try table.add(try test_Watch.span(0x2000_0010, 4, .access));
    try std.testing.expect(table.hit(0x2000_0010, 4, .write) != null);
    try std.testing.expect(table.hit(0x2000_0010, 4, .read) != null);
}

test "an access that straddles the range edge still overlaps" {
    var table = watch_table.Table{};
    _ = try table.add(try test_Watch.span(0x2000_0010, 4, .write));
    try std.testing.expect(table.hit(0x2000_000E, 4, .write) != null);
    try std.testing.expect(table.hit(0x2000_0013, 2, .write) != null);
    try std.testing.expectEqual(@as(?watch_table.Hit, null), table.hit(0x2000_000C, 4, .write));
    try std.testing.expectEqual(@as(?watch_table.Hit, null), table.hit(0x2000_0014, 4, .write));
}

test "every matching watch counts, the first set reports" {
    var table = watch_table.Table{};
    const first = try table.add(try test_Watch.span(0x2000_0010, 8, .access));
    const second = try table.add(try test_Watch.span(0x2000_0014, 4, .write));
    const got = table.hit(0x2000_0014, 4, .write).?;
    try std.testing.expectEqual(first, got.id);
    try std.testing.expectEqual(@as(u32, 1), table.get(second).?.seen);
}

test "a disabled watch neither counts nor stops" {
    var table = watch_table.Table{};
    const id = try table.add(try test_Watch.span(0x2000_0010, 4, .write));
    try table.setEnabled(id, false);
    try std.testing.expectEqual(@as(?watch_table.Hit, null), table.hit(0x2000_0010, 4, .write));
    try std.testing.expectEqual(@as(u32, 0), table.get(id).?.seen);
}

test "a range at the top of the address space does not wrap" {
    const watch = try test_Watch.span(0xFFFF_FFFC, 16, .write);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), watch.last);
    try std.testing.expect(!watch.overlaps(0x0000_0000, 4));
}

test "removing a watch keeps the rest and refuses a stale id" {
    var table = watch_table.Table{};
    const first = try table.add(try test_Watch.span(0x10, 4, .write));
    const second = try table.add(try test_Watch.span(0x20, 4, .write));
    try table.remove(first);
    try std.testing.expectEqual(second, table.entries()[0].id);
    try std.testing.expectError(error.NoSuchWatch, table.remove(first));
}

test "watch table saturates hit count and wraps next_id past maxInt without zero or collision" {
    var table = watch_table.Table{ .next_id = std.math.maxInt(watch_table.Id) };
    const first = try table.add(try test_Watch.span(0x2000_0000, 4, .write));
    const second = try table.add(try test_Watch.span(0x2000_0004, 4, .write));
    try std.testing.expectEqual(std.math.maxInt(watch_table.Id), first);
    try std.testing.expectEqual(@as(watch_table.Id, 1), second);
    table.slots[0].watch.seen = std.math.maxInt(u32);
    _ = table.hit(0x2000_0000, 4, .write);
    try std.testing.expectEqual(std.math.maxInt(u32), table.get(first).?.seen);
}
