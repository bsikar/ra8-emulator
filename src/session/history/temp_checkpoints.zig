//! Temporary hot checkpoints for slow segment replay (Slice 22.3).
//! Segments longer than 250 ms virtual time lay temporary in-memory
//! checkpoints at 100 ms intervals during unpaced silent replay.
const std = @import("std");

const position_mod = @import("position.zig");

pub const Position = position_mod.Position;

/// Segments exceeding this virtual duration are split with temporary checkpoints.
pub const slow_threshold_ns: u64 = 250 * std.time.ns_per_ms;

/// The cadence at which temporary checkpoints are laid down within a slow segment.
pub const temp_interval_ns: u64 = 100 * std.time.ns_per_ms;

/// Whether a segment duration warrants temporary checkpoint splitting.
fn isSlow(duration_ns: u64) bool {
    return duration_ns > slow_threshold_ns;
}

/// One in-memory temporary checkpoint holding a saved machine snapshot.
pub const TempCheckpoint = struct {
    position: Position,
    virtual_ns: u64,
    bytes: []u8,

    pub fn deinit(self: *TempCheckpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.bytes = &.{};
    }
};

/// In-memory store of temporary checkpoints laid down during segment replay.
pub const TempCheckpoints = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(TempCheckpoint) = .empty,

    pub fn init(allocator: std.mem.Allocator) TempCheckpoints {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *TempCheckpoints) void {
        self.clear();
        self.items.deinit(self.allocator);
    }

    /// Drops all temporary checkpoints and frees their save bytes.
    pub fn clear(self: *TempCheckpoints) void {
        for (self.items.items) |*entry| {
            entry.deinit(self.allocator);
        }
        self.items.clearRetainingCapacity();
    }

    pub fn count(self: *const TempCheckpoints) usize {
        return self.items.items.len;
    }

    /// Stores a temporary hot checkpoint, copying the machine state bytes.
    pub fn add(self: *TempCheckpoints, position: Position, virtual_ns: u64, bytes: []const u8) !void {
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.items.append(self.allocator, .{
            .position = position,
            .virtual_ns = virtual_ns,
            .bytes = copy,
        });
    }

    /// Finds the newest temporary checkpoint at or before `virtual_ns`.
    pub fn nearestAtOrBeforeNs(self: *const TempCheckpoints, virtual_ns: u64) ?TempCheckpoint {
        var best: ?TempCheckpoint = null;
        for (self.items.items) |entry| {
            if (entry.virtual_ns <= virtual_ns) {
                if (best == null or entry.virtual_ns > best.?.virtual_ns) {
                    best = entry;
                }
            }
        }
        return best;
    }

    /// Finds the newest temporary checkpoint at or before `pos`.
    pub fn nearestAtOrBefore(self: *const TempCheckpoints, pos: Position) ?TempCheckpoint {
        var best: ?TempCheckpoint = null;
        for (self.items.items) |entry| {
            if (entry.position.branch != pos.branch) continue;
            const ord = Position.order(entry.position, pos) orelse continue;
            if (ord != .gt) {
                if (best == null) {
                    best = entry;
                } else if (Position.order(entry.position, best.?.position)) |diff| {
                    if (diff == .gt) best = entry;
                }
            }
        }
        return best;
    }

    /// Calculates target timestamps for 100 ms split checkpoints if duration > 250 ms.
    pub fn planSplit(allocator: std.mem.Allocator, start_ns: u64, end_ns: u64) ![]u64 {
        if (end_ns <= start_ns) return allocator.alloc(u64, 0);
        const duration = end_ns - start_ns;
        if (!isSlow(duration)) return allocator.alloc(u64, 0);

        var list: std.ArrayList(u64) = .empty;
        errdefer list.deinit(allocator);

        var target = start_ns + temp_interval_ns;
        while (target < end_ns) : (target += temp_interval_ns) {
            try list.append(allocator, target);
        }
        return list.toOwnedSlice(allocator);
    }
};

const test_self = @This();

const temp_cp = test_self;

test "segment duration threshold identifies slow segments (> 250 ms)" {
    const ms = std.time.ns_per_ms;
    try std.testing.expect(!temp_cp.isSlow(0));
    try std.testing.expect(!temp_cp.isSlow(100 * ms));
    try std.testing.expect(!temp_cp.isSlow(250 * ms));
    try std.testing.expect(temp_cp.isSlow(250 * ms + 1));
    try std.testing.expect(temp_cp.isSlow(500 * ms));
    try std.testing.expect(temp_cp.isSlow(1000 * ms));
}

test "planSplit returns empty for segments <= 250 ms" {
    const gpa = std.testing.allocator;
    const ms = std.time.ns_per_ms;

    const short_plan = try temp_cp.TempCheckpoints.planSplit(gpa, 0, 200 * ms);
    defer gpa.free(short_plan);
    try std.testing.expectEqual(@as(usize, 0), short_plan.len);

    const boundary_plan = try temp_cp.TempCheckpoints.planSplit(gpa, 100 * ms, 350 * ms);
    defer gpa.free(boundary_plan);
    try std.testing.expectEqual(@as(usize, 0), boundary_plan.len);
}

test "planSplit lays checkpoints at 100 ms intervals for segments > 250 ms" {
    const gpa = std.testing.allocator;
    const ms = std.time.ns_per_ms;

    // 500 ms segment from 1000 ms to 1500 ms:
    // target intervals: 1100 ms, 1200 ms, 1300 ms, 1400 ms
    const plan = try temp_cp.TempCheckpoints.planSplit(gpa, 1000 * ms, 1500 * ms);
    defer gpa.free(plan);
    try std.testing.expectEqual(@as(usize, 4), plan.len);
    try std.testing.expectEqual(1100 * ms, plan[0]);
    try std.testing.expectEqual(1200 * ms, plan[1]);
    try std.testing.expectEqual(1300 * ms, plan[2]);
    try std.testing.expectEqual(1400 * ms, plan[3]);
}

test "temporary checkpoints store and query by virtual_ns and position" {
    const gpa = std.testing.allocator;
    var store = temp_cp.TempCheckpoints.init(gpa);
    defer store.deinit();

    const data1 = "snapshot-state-1";
    const data2 = "snapshot-state-2";
    const data3 = "snapshot-state-3";

    try store.add(.{ .branch = 0, .r = 100, .phase = .board, .o = 0 }, 100_000, data1);
    try store.add(.{ .branch = 0, .r = 200, .phase = .board, .o = 0 }, 200_000, data2);
    try store.add(.{ .branch = 0, .r = 300, .phase = .board, .o = 0 }, 300_000, data3);

    try std.testing.expectEqual(@as(usize, 3), store.count());

    // Lookup by virtual_ns
    const hit1 = store.nearestAtOrBeforeNs(150_000);
    try std.testing.expect(hit1 != null);
    try std.testing.expectEqual(@as(u64, 100_000), hit1.?.virtual_ns);
    try std.testing.expectEqualStrings(data1, hit1.?.bytes);

    const hit2 = store.nearestAtOrBeforeNs(200_000);
    try std.testing.expect(hit2 != null);
    try std.testing.expectEqual(@as(u64, 200_000), hit2.?.virtual_ns);
    try std.testing.expectEqualStrings(data2, hit2.?.bytes);

    const hit3 = store.nearestAtOrBeforeNs(50_000);
    try std.testing.expect(hit3 == null);

    // Lookup by Position
    const pos_hit = store.nearestAtOrBefore(.{ .branch = 0, .r = 250, .phase = .board, .o = 0 });
    try std.testing.expect(pos_hit != null);
    try std.testing.expectEqual(@as(u64, 200_000), pos_hit.?.virtual_ns);

    // Clearing releases entries
    store.clear();
    try std.testing.expectEqual(@as(usize, 0), store.count());
    try std.testing.expect(store.nearestAtOrBeforeNs(200_000) == null);
}
