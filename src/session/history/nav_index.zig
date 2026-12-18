//! Position-stamped navigation indexes (Slice 22.4).
//! Indexes frames, loop iterations (with k*n architectural slot counting),
//! markers/bookmarks, and RTOS thread switches / ISR transitions.
//! All position comparisons are line-aware.
const std = @import("std");

const branch_mod = @import("branch.zig");
const nav_entry = @import("nav_entry.zig");
const position_mod = @import("position.zig");
const ra8_chip = @import("ra8_chip");
const seek_target = @import("seek_target.zig");

pub const Position = position_mod.Position;
pub const BranchGraph = branch_mod.BranchGraph;
pub const BranchId = branch_mod.BranchId;

pub const FrameEntry = nav_entry.FrameEntry;
pub const IterationEntry = nav_entry.IterationEntry;
pub const MarkerArrival = nav_entry.MarkerArrival;
pub const RtosSwitch = nav_entry.RtosSwitch;
pub const IsrTransition = nav_entry.IsrTransition;
pub const CompareFn = nav_entry.CompareFn;

pub const NavIndex = struct {
    allocator: std.mem.Allocator,
    frames: std.ArrayListUnmanaged(FrameEntry) = .empty,
    iterations: std.ArrayListUnmanaged(IterationEntry) = .empty,
    marker_arrivals: std.ArrayListUnmanaged(MarkerArrival) = .empty,
    bookmarks: std.StringHashMapUnmanaged(Position) = .empty,
    rtos_switches: std.ArrayListUnmanaged(RtosSwitch) = .empty,
    isr_transitions: std.ArrayListUnmanaged(IsrTransition) = .empty,
    accumulated_slots: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) NavIndex {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *NavIndex) void {
        self.frames.deinit(self.allocator);
        self.iterations.deinit(self.allocator);
        for (self.marker_arrivals.items) |m| {
            self.allocator.free(m.name);
        }
        self.marker_arrivals.deinit(self.allocator);
        var it = self.bookmarks.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.bookmarks.deinit(self.allocator);
        self.rtos_switches.deinit(self.allocator);
        self.isr_transitions.deinit(self.allocator);
    }

    pub fn addFrame(self: *NavIndex, pos: Position, virtual_ns: u64) !u64 {
        const idx = self.frames.items.len;
        try self.frames.append(self.allocator, .{
            .index = idx,
            .position = pos,
            .virtual_ns = virtual_ns,
        });
        return idx;
    }

    /// Indexes a frame unless a replay passed back over one already indexed
    /// further on, so a seek's replay never lists the same frame twice.
    pub fn addFrameIfNotBehind(self: *NavIndex, pos: Position, virtual_ns: u64) !?u64 {
        if (self.frames.items.len > 0) {
            const last = self.frames.items[self.frames.items.len - 1].position;
            const order = position_mod.compare(pos, last) catch .gt;
            if (order == .lt) return null;
        }
        return try self.addFrame(pos, virtual_ns);
    }

    pub fn getFrame(self: *const NavIndex, index: u64) ?Position {
        if (index < self.frames.items.len) {
            return self.frames.items[@intCast(index)].position;
        }
        return null;
    }

    /// The virtual time the frame at `index` was captured at.
    pub fn getFrameNs(self: *const NavIndex, index: u64) ?u64 {
        if (index < self.frames.items.len) return self.frames.items[@intCast(index)].virtual_ns;
        return null;
    }

    pub fn frameCount(self: *const NavIndex) usize {
        return self.frames.items.len;
    }

    pub fn prevFrame(
        self: *const NavIndex,
        cursor: Position,
        cmp_ctx: ?*const anyopaque,
        cmp_fn: ?CompareFn,
    ) ?Position {
        return findAdjacent(self.frames.items, cursor, cmp_ctx, cmp_fn, .prev);
    }

    pub fn nextFrame(
        self: *const NavIndex,
        cursor: Position,
        cmp_ctx: ?*const anyopaque,
        cmp_fn: ?CompareFn,
    ) ?Position {
        return findAdjacent(self.frames.items, cursor, cmp_ctx, cmp_fn, .next);
    }

    /// Iterations stay in position order, so iteration n is the nth one
    /// indexed even when a replay fills in a stretch a restore skipped.
    pub fn addIteration(self: *NavIndex, pos: Position) !u64 {
        return self.addIterationAt(pos, self.accumulated_slots);
    }

    /// As `addIteration`, with the slots run up to `pos` given: an
    /// iteration filled in behind later ones has its own count, not theirs.
    pub fn addIterationAt(self: *NavIndex, pos: Position, slots: u64) !u64 {
        const items = self.iterations.items;
        var at = items.len;
        while (at > 0 and lineOrder(items[at - 1].position, pos) == .gt) {
            at -= 1;
        }
        try self.iterations.insert(self.allocator, at, .{ .n = at + 1, .position = pos, .slots = slots });
        for (self.iterations.items[at + 1 ..]) |*later| {
            later.n += 1;
        }
        return at + 1;
    }

    pub fn advanceSlots(self: *NavIndex, count: u64) void {
        self.accumulated_slots += count;
    }

    pub fn getIteration(self: *const NavIndex, n: u64) ?Position {
        if (n >= 1 and n <= self.iterations.items.len) {
            return self.iterations.items[@intCast(n - 1)].position;
        }
        return null;
    }

    pub fn getIterationSlots(self: *const NavIndex, n: u64) ?u64 {
        if (n >= 1 and n <= self.iterations.items.len) {
            return self.iterations.items[@intCast(n - 1)].slots;
        }
        return null;
    }

    pub fn iterationCount(self: *const NavIndex) usize {
        return self.iterations.items.len;
    }

    pub fn prevIteration(
        self: *const NavIndex,
        cursor: Position,
        cmp_ctx: ?*const anyopaque,
        cmp_fn: ?CompareFn,
    ) ?Position {
        return findAdjacent(self.iterations.items, cursor, cmp_ctx, cmp_fn, .prev);
    }

    pub fn nextIteration(
        self: *const NavIndex,
        cursor: Position,
        cmp_ctx: ?*const anyopaque,
        cmp_fn: ?CompareFn,
    ) ?Position {
        return findAdjacent(self.iterations.items, cursor, cmp_ctx, cmp_fn, .next);
    }

    pub fn addMarkerArrival(
        self: *NavIndex,
        name: []const u8,
        address: ?u32,
        pos: Position,
    ) !u64 {
        return self.addMarkerArrivalAt(name, address, pos, null);
    }

    /// An arrival indexed over a log of `end` bytes.
    pub fn addMarkerArrivalAt(
        self: *NavIndex,
        name: []const u8,
        address: ?u32,
        pos: Position,
        end: ?u64,
    ) !u64 {
        var nth: u64 = 1;
        for (self.marker_arrivals.items) |m| {
            if (std.mem.eql(u8, m.name, name)) {
                nth += 1;
            }
        }
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try self.marker_arrivals.append(self.allocator, .{
            .name = owned_name,
            .address = address,
            .position = pos,
            .nth = nth,
            .end = end,
        });
        return nth;
    }

    /// Drops every marker indexed over a log other than `end` bytes long: a
    /// history that grew past it has arrivals those markers do not hold,
    /// so they are armed again by the next request.
    pub fn dropStaleMarkers(self: *NavIndex, end: u64) void {
        var kept: usize = 0;
        for (self.marker_arrivals.items) |m| {
            if (m.end) |at| if (at != end) {
                self.allocator.free(m.name);
                continue;
            };
            self.marker_arrivals.items[kept] = m;
            kept += 1;
        }
        self.marker_arrivals.shrinkRetainingCapacity(kept);
    }

    pub fn getMarkerArrival(self: *const NavIndex, name: []const u8, nth: u64) ?Position {
        for (self.marker_arrivals.items) |m| {
            if (m.nth == nth and std.mem.eql(u8, m.name, name)) {
                return m.position;
            }
        }
        return null;
    }

    /// The nearest entry of one index before or after `cursor`.
    pub fn stepFrom(
        self: *const NavIndex,
        kind: @FieldType(seek_target.Step, "kind"),
        dir: @FieldType(seek_target.Step, "dir"),
        cursor: Position,
        cmp_ctx: ?*const anyopaque,
        cmp_fn: ?CompareFn,
    ) ?Position {
        const back = dir == .prev;
        return switch (kind) {
            .iteration,
            => if (back)
                self.prevIteration(cursor, cmp_ctx, cmp_fn)
            else
                self.nextIteration(cursor, cmp_ctx, cmp_fn),
            .rtos,
            => if (back)
                self.prevRtosSwitch(cursor, cmp_ctx, cmp_fn)
            else
                self.nextRtosSwitch(cursor, cmp_ctx, cmp_fn),
            .isr => if (back) self.prevIsr(cursor, cmp_ctx, cmp_fn) else self.nextIsr(cursor, cmp_ctx, cmp_fn),
        };
    }

    /// How many arrivals the marker `name` has indexed so far.
    pub fn markerArrivalCount(self: *const NavIndex, name: []const u8) usize {
        var count: usize = 0;
        for (self.marker_arrivals.items) |m| {
            if (std.mem.eql(u8, m.name, name)) count += 1;
        }
        return count;
    }

    pub fn getPointArrival(self: *const NavIndex, address: u32, nth: u64) ?Position {
        var seen: u64 = 0;
        for (self.marker_arrivals.items) |m| {
            if (m.address != null and m.address.? == address) {
                seen += 1;
                if (seen == nth) return m.position;
            }
        }
        return null;
    }

    pub fn setBookmark(self: *NavIndex, name: []const u8, pos: Position) !void {
        if (self.bookmarks.getEntry(name)) |entry| {
            entry.value_ptr.* = pos;
            return;
        }
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.bookmarks.put(self.allocator, owned, pos);
    }

    pub fn getBookmark(self: *const NavIndex, name: []const u8) ?Position {
        return self.bookmarks.get(name);
    }

    pub fn addRtosSwitch(
        self: *NavIndex,
        from_thread: u32,
        to_thread: u32,
        pos: Position,
        core: u1,
    ) !void {
        try self.rtos_switches.append(self.allocator, .{
            .from_thread = from_thread,
            .to_thread = to_thread,
            .position = pos,
            .core = core,
        });
    }

    pub fn rtosSwitchCount(self: *const NavIndex) usize {
        return self.rtos_switches.items.len;
    }

    pub fn prevRtosSwitch(
        self: *const NavIndex,
        cursor: Position,
        cmp_ctx: ?*const anyopaque,
        cmp_fn: ?CompareFn,
    ) ?Position {
        return findAdjacent(self.rtos_switches.items, cursor, cmp_ctx, cmp_fn, .prev);
    }

    pub fn nextRtosSwitch(
        self: *const NavIndex,
        cursor: Position,
        cmp_ctx: ?*const anyopaque,
        cmp_fn: ?CompareFn,
    ) ?Position {
        return findAdjacent(self.rtos_switches.items, cursor, cmp_ctx, cmp_fn, .next);
    }

    pub fn addIsr(
        self: *NavIndex,
        exception: u16,
        is_entry: bool,
        pos: Position,
        core: u1,
    ) !void {
        try self.isr_transitions.append(self.allocator, .{
            .exception = exception,
            .is_entry = is_entry,
            .position = pos,
            .core = core,
        });
    }

    pub fn isrTransitionCount(self: *const NavIndex) usize {
        return self.isr_transitions.items.len;
    }

    pub fn prevIsr(self: *const NavIndex, cursor: Position, cmp_ctx: ?*const anyopaque, cmp_fn: ?CompareFn) ?Position {
        return findAdjacent(self.isr_transitions.items, cursor, cmp_ctx, cmp_fn, .prev);
    }

    pub fn nextIsr(self: *const NavIndex, cursor: Position, cmp_ctx: ?*const anyopaque, cmp_fn: ?CompareFn) ?Position {
        return findAdjacent(self.isr_transitions.items, cursor, cmp_ctx, cmp_fn, .next);
    }
};

fn findAdjacent(
    items: anytype,
    cursor: Position,
    cmp_ctx: ?*const anyopaque,
    cmp_fn: ?CompareFn,
    dir: enum { prev, next },
) ?Position {
    var best: ?Position = null;
    const target_ord: std.math.Order = if (dir == .prev) .lt else .gt;
    const better_ord: std.math.Order = if (dir == .prev) .gt else .lt;
    for (items) |item| {
        const ord = comparePos(cmp_ctx, cmp_fn, item.position, cursor);
        if (ord == target_ord) {
            if (best == null or comparePos(cmp_ctx, cmp_fn, item.position, best.?) == better_ord) {
                best = item.position;
            }
        }
    }
    return best;
}

fn comparePos(
    ctx: ?*const anyopaque,
    cmp_fn: ?CompareFn,
    a: Position,
    b: Position,
) std.math.Order {
    if (cmp_fn) |f| return f(ctx, a, b);
    return position_mod.compare(a, b) catch .eq;
}

/// A total order on positions, the line breaking ties.
fn lineOrder(a: Position, b: Position) std.math.Order {
    const order = branch_mod.scalarOrder(a, b);
    return if (order != .eq) order else std.math.order(a.branch, b.branch);
}

// --- tests ---

const test_self = @This();

const nav_index = test_self;
const scheduler = ra8_chip.core.scheduler;

const Pos = scheduler.Position;
const Phase = position_mod.Phase;

fn test_pos(branch: u32, r: u64, phase: Phase) Pos {
    return .{ .branch = branch, .r = r, .phase = phase, .o = 0, .gap = .retired };
}

test "nav index records and looks up frames with line-aware prev and next" {
    const allocator = std.testing.allocator;
    var idx = nav_index.NavIndex.init(allocator);
    defer idx.deinit();

    const f0 = try idx.addFrame(test_pos(0, 10, .board), 10_000);
    const f1 = try idx.addFrame(test_pos(0, 20, .board), 20_000);
    const f2 = try idx.addFrame(test_pos(0, 30, .board), 30_000);

    try std.testing.expectEqual(@as(u64, 0), f0);
    try std.testing.expectEqual(@as(u64, 1), f1);
    try std.testing.expectEqual(@as(u64, 2), f2);
    try std.testing.expectEqual(@as(usize, 3), idx.frameCount());

    try std.testing.expectEqual(test_pos(0, 20, .board), idx.getFrame(1).?);
    try std.testing.expectEqual(@as(?Pos, null), idx.getFrame(99));

    // prevFrame from round 25 returns frame 1 at round 20
    const prev = idx.prevFrame(test_pos(0, 25, .board), null, null);
    try std.testing.expect(prev != null);
    try std.testing.expectEqual(test_pos(0, 20, .board), prev.?);

    // nextFrame from round 15 returns frame 1 at round 20
    const next = idx.nextFrame(test_pos(0, 15, .board), null, null);
    try std.testing.expect(next != null);
    try std.testing.expectEqual(test_pos(0, 20, .board), next.?);
}

test "iteration indexing counts architectural slots with skipped trip advances" {
    const allocator = std.testing.allocator;
    var idx = nav_index.NavIndex.init(allocator);
    defer idx.deinit();

    idx.advanceSlots(100);
    const it1 = try idx.addIteration(test_pos(0, 50, .cpu0));
    try std.testing.expectEqual(@as(u64, 1), it1);
    try std.testing.expectEqual(@as(u64, 100), idx.getIterationSlots(1).?);

    // Skip trip of k=10 iterations of n=4 instructions = 40 slots
    idx.advanceSlots(4 * 10);
    idx.advanceSlots(50);
    const it2 = try idx.addIteration(test_pos(0, 120, .cpu0));
    try std.testing.expectEqual(@as(u64, 2), it2);
    // 100 + 40 + 50 = 190 slots
    try std.testing.expectEqual(@as(u64, 190), idx.getIterationSlots(2).?);

    try std.testing.expectEqual(test_pos(0, 50, .cpu0), idx.getIteration(1).?);
    try std.testing.expectEqual(test_pos(0, 120, .cpu0), idx.getIteration(2).?);
    try std.testing.expectEqual(@as(?Pos, null), idx.getIteration(3));
}

test "marker arrivals and bookmarks index positions faithfully" {
    const allocator = std.testing.allocator;
    var idx = nav_index.NavIndex.init(allocator);
    defer idx.deinit();

    const arr1 = try idx.addMarkerArrival("loop_start", 0x0800_1000, test_pos(0, 10, .cpu0));
    const arr2 = try idx.addMarkerArrival("loop_start", 0x0800_1000, test_pos(0, 40, .cpu0));
    try std.testing.expectEqual(@as(u64, 1), arr1);
    try std.testing.expectEqual(@as(u64, 2), arr2);

    try std.testing.expectEqual(test_pos(0, 10, .cpu0), idx.getMarkerArrival("loop_start", 1).?);
    try std.testing.expectEqual(test_pos(0, 40, .cpu0), idx.getMarkerArrival("loop_start", 2).?);
    try std.testing.expectEqual(@as(?Pos, null), idx.getMarkerArrival("loop_start", 3));

    // By point address
    try std.testing.expectEqual(test_pos(0, 10, .cpu0), idx.getPointArrival(0x0800_1000, 1).?);
    try std.testing.expectEqual(test_pos(0, 40, .cpu0), idx.getPointArrival(0x0800_1000, 2).?);
    try std.testing.expectEqual(@as(?Pos, null), idx.getPointArrival(0x0800_1000, 3));

    // Bookmarks
    try idx.setBookmark("checkpoint_alpha", test_pos(0, 100, .board));
    try std.testing.expectEqual(test_pos(0, 100, .board), idx.getBookmark("checkpoint_alpha").?);
    try std.testing.expectEqual(@as(?Pos, null), idx.getBookmark("non_existent"));
}

test "rtos thread switches and isr events are indexed by position" {
    const allocator = std.testing.allocator;
    var idx = nav_index.NavIndex.init(allocator);
    defer idx.deinit();

    try idx.addRtosSwitch(0x1000, 0x2000, test_pos(0, 15, .cpu0), 0);
    try idx.addRtosSwitch(0x2000, 0x3000, test_pos(0, 45, .cpu0), 0);
    try std.testing.expectEqual(@as(usize, 2), idx.rtosSwitchCount());

    const prev_sw = idx.prevRtosSwitch(test_pos(0, 30, .cpu0), null, null);
    try std.testing.expect(prev_sw != null);
    try std.testing.expectEqual(test_pos(0, 15, .cpu0), prev_sw.?);

    const next_sw = idx.nextRtosSwitch(test_pos(0, 30, .cpu0), null, null);
    try std.testing.expect(next_sw != null);
    try std.testing.expectEqual(test_pos(0, 45, .cpu0), next_sw.?);

    try idx.addIsr(15, true, test_pos(0, 22, .cpu0), 0);
    try idx.addIsr(15, false, test_pos(0, 28, .cpu0), 0);
    try std.testing.expectEqual(@as(usize, 2), idx.isrTransitionCount());

    const prev_isr = idx.prevIsr(test_pos(0, 25, .cpu0), null, null);
    try std.testing.expect(prev_isr != null);
    try std.testing.expectEqual(test_pos(0, 22, .cpu0), prev_isr.?);

    const next_isr = idx.nextIsr(test_pos(0, 25, .cpu0), null, null);
    try std.testing.expect(next_isr != null);
    try std.testing.expectEqual(test_pos(0, 28, .cpu0), next_isr.?);
}
