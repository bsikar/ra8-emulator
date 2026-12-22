//! Pack file compaction planning and garbage ratio computation.
//!
//! Evaluates pack files against all live object identities reachable across
//! every kept manifest on every branch line, plus pinned bookmarks and pictures.
//! When a pack's dead/garbage bytes exceed 30%, a pure compaction plan is
//! computed specifying which live objects to copy into a new consolidated pack
//! and which packs become obsolete.
const std = @import("std");

const manifest_mod = @import("manifest.zig");
const ObjectId = @import("object_id.zig").ObjectId;
const pack_index = @import("pack_index.zig");
const pack_mod = @import("pack.zig");
const ra8_chip = @import("ra8_chip");
const test_object_id = @import("object_id.zig");

const trigger_percent: u32 = 30;

pub const LiveSet = std.AutoHashMap([16]u8, void);

const LiveObject = struct {
    object_id: ObjectId,
    pack_id: u32,
    pack_offset: u64,
    compressed_len: u32,
    uncompressed_len: u32,
};

const PackStats = struct {
    pack_id: u32,
    total_entries: usize,
    live_entries: usize,
    dead_entries: usize,
    total_bytes: u64,
    live_bytes: u64,
    dead_bytes: u64,
    needs_compaction: bool,

    pub fn garbageRatio(self: PackStats) f64 {
        if (self.total_bytes == 0) return 0.0;
        return @as(f64, @floatFromInt(self.dead_bytes)) / @as(f64, @floatFromInt(self.total_bytes));
    }
};

const CompactionPlan = struct {
    new_pack_id: u32,
    copy_objects: []LiveObject,
    obsolete_packs: []u32,
    pack_stats: []PackStats,

    pub fn deinit(self: *CompactionPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.copy_objects);
        allocator.free(self.obsolete_packs);
        allocator.free(self.pack_stats);
        self.* = undefined;
    }
};

/// Returns true when dead bytes strictly exceed 30% of total pack bytes.
fn shouldCompact(dead_bytes: u64, total_bytes: u64) bool {
    if (total_bytes == 0) return false;
    return (dead_bytes * 100) > (total_bytes * trigger_percent);
}

/// Builds the comprehensive set of live object identities across all manifests
/// from all branches plus pinned bookmark objects and pictures.
fn buildLiveSet(
    allocator: std.mem.Allocator,
    manifests: []const *const manifest_mod.Manifest,
    pinned_objects: []const ObjectId,
) !LiveSet {
    var set = LiveSet.init(allocator);
    errdefer set.deinit();

    for (manifests) |m| {
        for (m.pages) |p| {
            try set.put(p.object.bytes, {});
        }
        for (m.blobs) |b| {
            try set.put(b.object.bytes, {});
        }
        if (m.picture) |pic| {
            try set.put(pic.bytes, {});
        }
    }
    for (pinned_objects) |pin| {
        try set.put(pin.bytes, {});
    }
    return set;
}

/// Analyzes an individual pack index against the live set.
fn inspectPack(pack: pack_index.Index, live_set: *const LiveSet) PackStats {
    var live_entries: usize = 0;
    var dead_entries: usize = 0;
    var live_bytes: u64 = 0;
    var dead_bytes: u64 = 0;

    for (pack.entries) |entry| {
        const item_bytes = @as(u64, entry.compressed_len) + pack_mod.record_overhead;
        if (live_set.contains(entry.object_id.bytes)) {
            live_entries += 1;
            live_bytes += item_bytes;
        } else {
            dead_entries += 1;
            dead_bytes += item_bytes;
        }
    }

    const total_bytes = live_bytes + dead_bytes;
    return .{
        .pack_id = pack.pack_id,
        .total_entries = pack.entries.len,
        .live_entries = live_entries,
        .dead_entries = dead_entries,
        .total_bytes = total_bytes,
        .live_bytes = live_bytes,
        .dead_bytes = dead_bytes,
        .needs_compaction = shouldCompact(dead_bytes, total_bytes),
    };
}

/// Computes the compaction plan across all provided pack indexes.
pub fn planCompaction(
    allocator: std.mem.Allocator,
    packs: []const pack_index.Index,
    live_set: *const LiveSet,
    new_pack_id: u32,
) !CompactionPlan {
    const stats_slice = try allocator.alloc(PackStats, packs.len);
    errdefer allocator.free(stats_slice);

    var obsolete_count: usize = 0;
    var live_to_copy_count: usize = 0;

    for (packs, 0..) |pack, i| {
        stats_slice[i] = inspectPack(pack, live_set);
        if (stats_slice[i].needs_compaction) {
            obsolete_count += 1;
            live_to_copy_count += stats_slice[i].live_entries;
        }
    }

    const obsolete_packs = try allocator.alloc(u32, obsolete_count);
    errdefer allocator.free(obsolete_packs);

    var copy_list: std.ArrayList(LiveObject) = .empty;
    defer copy_list.deinit(allocator);

    var seen_live = std.AutoHashMap([16]u8, void).init(allocator);
    defer seen_live.deinit();

    var obs_idx: usize = 0;

    for (packs, 0..) |pack, i| {
        if (!stats_slice[i].needs_compaction) continue;

        obsolete_packs[obs_idx] = pack.pack_id;
        obs_idx += 1;

        try appendLivePackEntries(allocator, pack, live_set, &seen_live, &copy_list);
    }

    std.mem.sort(LiveObject, copy_list.items, {}, struct {
        fn lessThan(_: void, a: LiveObject, b: LiveObject) bool {
            return a.object_id.order(b.object_id) == .lt;
        }
    }.lessThan);

    const copy_objects = try copy_list.toOwnedSlice(allocator);
    errdefer allocator.free(copy_objects);

    return .{
        .new_pack_id = new_pack_id,
        .copy_objects = copy_objects,
        .obsolete_packs = obsolete_packs,
        .pack_stats = stats_slice,
    };
}

fn appendLivePackEntries(
    allocator: std.mem.Allocator,
    pack: pack_index.Index,
    live_set: *const LiveSet,
    seen_live: *std.AutoHashMap([16]u8, void),
    copy_list: *std.ArrayList(LiveObject),
) !void {
    for (pack.entries) |entry| {
        if (!live_set.contains(entry.object_id.bytes)) continue;
        const gop = try seen_live.getOrPut(entry.object_id.bytes);
        if (gop.found_existing) continue;
        try copy_list.append(allocator, .{
            .object_id = entry.object_id,
            .pack_id = pack.pack_id,
            .pack_offset = entry.pack_offset,
            .compressed_len = entry.compressed_len,
            .uncompressed_len = entry.uncompressed_len,
        });
    }
}

const test_self = @This();

const test_compaction = test_self;
const test_ObjectId = test_object_id.ObjectId;
const Position = ra8_chip.core.scheduler.Position;

test "compaction shouldCompact boundary at exactly 30%" {
    // 0 out of 100: 0% -> false
    try std.testing.expect(!test_compaction.shouldCompact(0, 100));
    // 29 out of 100: 29% -> false
    try std.testing.expect(!test_compaction.shouldCompact(29, 100));
    // 30 out of 100: exactly 30% -> false (boundary test: strictly > 30% required)
    try std.testing.expect(!test_compaction.shouldCompact(30, 100));
    // 31 out of 100: 31% -> true
    try std.testing.expect(test_compaction.shouldCompact(31, 100));
    // 300 out of 1000: exactly 30% -> false
    try std.testing.expect(!test_compaction.shouldCompact(300, 1000));
    // 301 out of 1000: 30.1% -> true
    try std.testing.expect(test_compaction.shouldCompact(301, 1000));
}

test "compaction planCompaction triggers only on packs exceeding 30% garbage" {
    const allocator = std.testing.allocator;

    var live_set = test_compaction.LiveSet.init(allocator);
    defer live_set.deinit();

    const obj_live1 = test_ObjectId.compute("live_object_1");
    const obj_live2 = test_ObjectId.compute("live_object_2");
    const obj_dead1 = test_ObjectId.compute("dead_object_1");
    const obj_dead2 = test_ObjectId.compute("dead_object_2");

    try live_set.put(obj_live1.bytes, {});
    try live_set.put(obj_live2.bytes, {});

    // Pack 1: 2 live objects, 0 dead objects (0% dead -> no compaction)
    var entries_pack1 = [_]pack_index.Entry{
        .{
            .object_id = obj_live1,
            .xxh3_prefilter = 0,
            .pack_offset = 0,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
        .{
            .object_id = obj_live2,
            .xxh3_prefilter = 0,
            .pack_offset = 132,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
    };
    const pack1 = pack_index.Index{ .pack_id = 1, .entries = &entries_pack1 };

    // Pack 2: 1 live object, 2 dead objects (~66% dead -> triggers compaction)
    var entries_pack2 = [_]pack_index.Entry{
        .{
            .object_id = obj_live1,
            .xxh3_prefilter = 0,
            .pack_offset = 0,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
        .{
            .object_id = obj_dead1,
            .xxh3_prefilter = 0,
            .pack_offset = 132,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
        .{
            .object_id = obj_dead2,
            .xxh3_prefilter = 0,
            .pack_offset = 264,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
    };
    const pack2 = pack_index.Index{ .pack_id = 2, .entries = &entries_pack2 };

    const packs = [_]pack_index.Index{ pack1, pack2 };
    var plan = try test_compaction.planCompaction(allocator, &packs, &live_set, 10);
    defer plan.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 10), plan.new_pack_id);
    // Only pack 2 should be marked obsolete
    try std.testing.expectEqual(@as(usize, 1), plan.obsolete_packs.len);
    try std.testing.expectEqual(@as(u32, 2), plan.obsolete_packs[0]);
    // The single live object from pack 2 should be copied
    try std.testing.expectEqual(@as(usize, 1), plan.copy_objects.len);
    try std.testing.expect(plan.copy_objects[0].object_id.eql(obj_live1));
    try std.testing.expectEqual(@as(u32, 2), plan.copy_objects[0].pack_id);
}

test "compaction cross-line liveness keeps objects referenced only by non-active branches" {
    const allocator = std.testing.allocator;

    const obj_branch0 = test_ObjectId.compute("branch0_only_obj");
    const obj_branch1 = test_ObjectId.compute("branch1_only_obj");
    const obj_orphaned = test_ObjectId.compute("orphaned_obj");

    // Manifest for Branch 0 (non-active line)
    var pages0 = [_]manifest_mod.PageRef{
        .{ .space = .cpu0_sram, .page_index = 0, .object = obj_branch0 },
    };
    const m0 = manifest_mod.Manifest{
        .position = Position{ .branch = 0, .r = 10 },
        .checkpoint_id = 1,
        .picture = null,
        .pages = &pages0,
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    // Manifest for Branch 1 (active line)
    var pages1 = [_]manifest_mod.PageRef{
        .{ .space = .cpu0_sram, .page_index = 0, .object = obj_branch1 },
    };
    const m1 = manifest_mod.Manifest{
        .position = Position{ .branch = 1, .r = 20 },
        .checkpoint_id = 2,
        .picture = null,
        .pages = &pages1,
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    const manifests = [_]*const manifest_mod.Manifest{ &m0, &m1 };
    var live_set = try test_compaction.buildLiveSet(allocator, &manifests, &.{});
    defer live_set.deinit();

    // Verify both branch objects are live
    try std.testing.expect(live_set.contains(obj_branch0.bytes));
    try std.testing.expect(live_set.contains(obj_branch1.bytes));
    try std.testing.expect(!live_set.contains(obj_orphaned.bytes));

    // Pack with all three objects (1/3 dead = 33.3% > 30% -> compacts)
    var pack_entries = [_]pack_index.Entry{
        .{
            .object_id = obj_branch0,
            .xxh3_prefilter = 0,
            .pack_offset = 0,
            .compressed_len = 100,
            .uncompressed_len = 100,
        },
        .{
            .object_id = obj_branch1,
            .xxh3_prefilter = 0,
            .pack_offset = 132,
            .compressed_len = 100,
            .uncompressed_len = 100,
        },
        .{
            .object_id = obj_orphaned,
            .xxh3_prefilter = 0,
            .pack_offset = 264,
            .compressed_len = 100,
            .uncompressed_len = 100,
        },
    };
    const pack = pack_index.Index{ .pack_id = 5, .entries = &pack_entries };

    var plan = try test_compaction.planCompaction(allocator, &.{pack}, &live_set, 99);
    defer plan.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), plan.obsolete_packs.len);
    // Both live objects from Branch 0 and Branch 1 must be preserved in copy_objects
    try std.testing.expectEqual(@as(usize, 2), plan.copy_objects.len);
}

test "compaction deduplicates live objects present in multiple obsolete packs" {
    const allocator = std.testing.allocator;

    var live_set = test_compaction.LiveSet.init(allocator);
    defer live_set.deinit();

    const obj_live1 = test_ObjectId.compute("live_object_1");
    const obj_dead1 = test_ObjectId.compute("dead_object_1");
    const obj_dead2 = test_ObjectId.compute("dead_object_2");

    try live_set.put(obj_live1.bytes, {});

    // Pack 1: contains obj_live1 and obj_dead1 (50% dead -> compacts)
    var entries_pack1 = [_]pack_index.Entry{
        .{
            .object_id = obj_live1,
            .xxh3_prefilter = 0,
            .pack_offset = 0,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
        .{
            .object_id = obj_dead1,
            .xxh3_prefilter = 0,
            .pack_offset = 132,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
    };
    const pack1 = pack_index.Index{ .pack_id = 1, .entries = &entries_pack1 };

    // Pack 2: ALSO contains obj_live1 and obj_dead2 (50% dead -> compacts)
    var entries_pack2 = [_]pack_index.Entry{
        .{
            .object_id = obj_live1,
            .xxh3_prefilter = 0,
            .pack_offset = 0,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
        .{
            .object_id = obj_dead2,
            .xxh3_prefilter = 0,
            .pack_offset = 132,
            .compressed_len = 100,
            .uncompressed_len = 200,
        },
    };
    const pack2 = pack_index.Index{ .pack_id = 2, .entries = &entries_pack2 };

    const packs = [_]pack_index.Index{ pack1, pack2 };
    var plan = try test_compaction.planCompaction(allocator, &packs, &live_set, 20);
    defer plan.deinit(allocator);

    // Both packs are obsolete
    try std.testing.expectEqual(@as(usize, 2), plan.obsolete_packs.len);
    // obj_live1 must appear in copy_objects EXACTLY ONCE (no duplicates)
    try std.testing.expectEqual(@as(usize, 1), plan.copy_objects.len);
    try std.testing.expect(plan.copy_objects[0].object_id.eql(obj_live1));
}
