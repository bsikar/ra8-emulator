//! Explicit confirmed history re-rooting.
//!
//! Re-roots the history graph at a selected checkpoint: history strictly
//! before the new root along the target lineage is dropped, and objects
//! referenced solely by the discarded history are identified as unreachable
//! for reclamation.
//!
//! Protections & Refusals:
//!  - Refuses without explicit confirmation flag (Error.NotConfirmed).
//!  - Refuses if any pinned bookmark or pinned branch exists prior to the
//!    new root (Error.PinnedHistory).
//!  - Refuses if the target checkpoint does not exist (Error.NoSuchCheckpoint).
const std = @import("std");

const branch_mod = @import("branch.zig");
const manifest_mod = @import("manifest.zig");
const ObjectId = @import("object_id.zig").ObjectId;
const Position = @import("position.zig").Position;
const ra8_chip = @import("ra8_chip");
const test_object_id = @import("object_id.zig");

pub const Error = error{
    NotConfirmed,
    NoSuchCheckpoint,
    PinnedHistory,
    OutOfMemory,
};

pub const CheckpointEntry = struct {
    id: u32,
    position: Position,
    manifest: *const manifest_mod.Manifest,
    pinned: bool = false,
};

pub const RerootPlan = struct {
    new_root_checkpoint: u32,
    new_root_position: Position,
    dropped_checkpoints: []u32,
    dropped_branches: []branch_mod.BranchId,
    unreachable_objects: []ObjectId,

    pub fn deinit(self: *RerootPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.dropped_checkpoints);
        allocator.free(self.dropped_branches);
        allocator.free(self.unreachable_objects);
        self.* = undefined;
    }
};

fn isPriorToTarget(graph: ?*const branch_mod.BranchGraph, p: Position, target: Position) bool {
    const g = graph orelse {
        if (p.branch != target.branch) return false;
        return branch_mod.scalarOrder(p, target) == .lt;
    };
    if (p.branch == target.branch) {
        return branch_mod.scalarOrder(p, target) == .lt;
    }
    if (!g.isAncestorOrSelf(p.branch, target.branch)) return false;
    const order = g.compareOnLine(target.branch, p, target) catch return false;
    return order == .lt;
}

fn checkPinProtections(
    target_pos: Position,
    checkpoints: []const CheckpointEntry,
    graph: ?*const branch_mod.BranchGraph,
) Error!void {
    for (checkpoints) |cp| {
        if (isPriorToTarget(graph, cp.position, target_pos)) {
            if (cp.pinned) return Error.PinnedHistory;
        }
    }

    if (graph) |g| {
        var it = g.nodes.valueIterator();
        while (it.next()) |node| {
            if (node.pins > 0) {
                if (isPriorToTarget(graph, node.fork_at, target_pos) or
                    isPriorToTarget(graph, node.recorded_end, target_pos))
                {
                    return Error.PinnedHistory;
                }
            }
        }
    }
}

fn collectUnreachableObjects(
    allocator: std.mem.Allocator,
    target_pos: Position,
    checkpoints: []const CheckpointEntry,
    graph: ?*const branch_mod.BranchGraph,
    extra_live_objects: []const ObjectId,
) ![]ObjectId {
    var kept_set = std.AutoHashMap([16]u8, void).init(allocator);
    defer kept_set.deinit();

    for (checkpoints) |cp| {
        if (!isPriorToTarget(graph, cp.position, target_pos)) {
            for (cp.manifest.pages) |p| {
                try kept_set.put(p.object.bytes, {});
            }
            for (cp.manifest.blobs) |b| {
                try kept_set.put(b.object.bytes, {});
            }
            if (cp.manifest.picture) |pic| try kept_set.put(pic.bytes, {});
        }
    }
    for (extra_live_objects) |obj| {
        try kept_set.put(obj.bytes, {});
    }

    var dead_map = std.AutoHashMap([16]u8, ObjectId).init(allocator);
    defer dead_map.deinit();

    for (checkpoints) |cp| {
        if (isPriorToTarget(graph, cp.position, target_pos)) {
            for (cp.manifest.pages) |p| {
                if (!kept_set.contains(p.object.bytes)) {
                    try dead_map.put(p.object.bytes, p.object);
                }
            }
            for (cp.manifest.blobs) |b| {
                if (!kept_set.contains(b.object.bytes)) {
                    try dead_map.put(b.object.bytes, b.object);
                }
            }
            if (cp.manifest.picture) |pic| {
                if (!kept_set.contains(pic.bytes)) {
                    try dead_map.put(pic.bytes, pic);
                }
            }
        }
    }

    const dead_list = try allocator.alloc(ObjectId, dead_map.count());
    var idx: usize = 0;
    var val_it = dead_map.valueIterator();
    while (val_it.next()) |obj| {
        dead_list[idx] = obj.*;
        idx += 1;
    }
    return dead_list;
}

fn collectDroppedBranches(
    allocator: std.mem.Allocator,
    target_pos: Position,
    graph: ?*const branch_mod.BranchGraph,
) ![]branch_mod.BranchId {
    var dropped_branches_list: std.ArrayList(branch_mod.BranchId) = .empty;
    defer dropped_branches_list.deinit(allocator);

    const g = graph orelse return allocator.alloc(branch_mod.BranchId, 0);
    var it = g.nodes.valueIterator();
    while (it.next()) |node| {
        if (node.id != branch_mod.root_branch_id) {
            if (isPriorToTarget(graph, node.recorded_end, target_pos) and
                !g.isAncestorOrSelf(node.id, target_pos.branch))
            {
                var has_surviving_child = false;
                var cit = g.nodes.valueIterator();
                while (cit.next()) |other| {
                    if (other.id != node.id and g.isAncestorOrSelf(node.id, other.id)) {
                        if (!isPriorToTarget(graph, other.recorded_end, target_pos)) {
                            has_surviving_child = true;
                            break;
                        }
                    }
                }
                if (!has_surviving_child) {
                    try dropped_branches_list.append(allocator, node.id);
                }
            }
        }
    }
    return try dropped_branches_list.toOwnedSlice(allocator);
}

/// Computes the re-root plan, validating confirmations and pin protections.
pub fn planReroot(
    allocator: std.mem.Allocator,
    target_id: u32,
    confirm: bool,
    checkpoints: []const CheckpointEntry,
    graph: ?*const branch_mod.BranchGraph,
    extra_live_objects: []const ObjectId,
) Error!RerootPlan {
    if (!confirm) return Error.NotConfirmed;

    var target_idx: ?usize = null;
    for (checkpoints, 0..) |cp, i| {
        if (cp.id == target_id) {
            target_idx = i;
            break;
        }
    }
    const t_idx = target_idx orelse return Error.NoSuchCheckpoint;
    const target_cp = checkpoints[t_idx];

    try checkPinProtections(target_cp.position, checkpoints, graph);

    var drop_cp_count: usize = 0;
    for (checkpoints) |cp| {
        if (isPriorToTarget(graph, cp.position, target_cp.position)) {
            drop_cp_count += 1;
        }
    }

    const dropped_cps = try allocator.alloc(u32, drop_cp_count);
    errdefer allocator.free(dropped_cps);
    var d_idx: usize = 0;
    for (checkpoints) |cp| {
        if (isPriorToTarget(graph, cp.position, target_cp.position)) {
            dropped_cps[d_idx] = cp.id;
            d_idx += 1;
        }
    }

    const dropped_branches = try collectDroppedBranches(allocator, target_cp.position, graph);
    errdefer allocator.free(dropped_branches);

    const unreachable_list = try collectUnreachableObjects(
        allocator,
        target_cp.position,
        checkpoints,
        graph,
        extra_live_objects,
    );

    return .{
        .new_root_checkpoint = target_id,
        .new_root_position = target_cp.position,
        .dropped_checkpoints = dropped_cps,
        .dropped_branches = dropped_branches,
        .unreachable_objects = unreachable_list,
    };
}

const test_self = @This();

const reroot = test_self;
const test_CheckpointEntry = reroot.CheckpointEntry;
const test_Position = ra8_chip.core.scheduler.Position;
const test_ObjectId = test_object_id.ObjectId;

test "reroot refuses without explicit confirmation flag" {
    const allocator = std.testing.allocator;

    const manifest0 = manifest_mod.Manifest{
        .position = test_Position{ .r = 0 },
        .checkpoint_id = 0,
        .picture = null,
        .pages = &.{},
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    const checkpoints = [_]test_CheckpointEntry{
        .{ .id = 0, .position = test_Position{ .r = 0 }, .manifest = &manifest0 },
    };

    const res = reroot.planReroot(allocator, 0, false, &checkpoints, null, &.{});
    try std.testing.expectError(reroot.Error.NotConfirmed, res);
}

test "reroot refuses if target checkpoint does not exist" {
    const allocator = std.testing.allocator;

    const manifest0 = manifest_mod.Manifest{
        .position = test_Position{ .r = 0 },
        .checkpoint_id = 0,
        .picture = null,
        .pages = &.{},
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    const checkpoints = [_]test_CheckpointEntry{
        .{ .id = 0, .position = test_Position{ .r = 0 }, .manifest = &manifest0 },
    };

    const res = reroot.planReroot(allocator, 999, true, &checkpoints, null, &.{});
    try std.testing.expectError(reroot.Error.NoSuchCheckpoint, res);
}

test "reroot refuses if history before target contains a pin" {
    const allocator = std.testing.allocator;

    const manifest0 = manifest_mod.Manifest{
        .position = test_Position{ .r = 10 },
        .checkpoint_id = 0,
        .picture = null,
        .pages = &.{},
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };
    const manifest1 = manifest_mod.Manifest{
        .position = test_Position{ .r = 20 },
        .checkpoint_id = 1,
        .picture = null,
        .pages = &.{},
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    // Checkpoint 0 is pinned and sits before new root at Checkpoint 1
    const checkpoints = [_]test_CheckpointEntry{
        .{ .id = 0, .position = test_Position{ .r = 10 }, .manifest = &manifest0, .pinned = true },
        .{ .id = 1, .position = test_Position{ .r = 20 }, .manifest = &manifest1, .pinned = false },
    };

    const res = reroot.planReroot(allocator, 1, true, &checkpoints, null, &.{});
    try std.testing.expectError(reroot.Error.PinnedHistory, res);
}

test "reroot refuses if branch graph has pinned branch before new root" {
    const allocator = std.testing.allocator;

    var graph = try branch_mod.BranchGraph.init(allocator);
    defer graph.deinit();

    // Create a child branch at round 10 with pins = 1
    const child_id = try graph.addBranch(0, test_Position{ .r = 10 }, .base, 0);
    var node = graph.get(child_id).?;
    node.pins = 1;
    node.recorded_end = test_Position{ .r = 15 };
    try graph.insertNode(node);

    const manifest0 = manifest_mod.Manifest{
        .position = test_Position{ .r = 10 },
        .checkpoint_id = 0,
        .picture = null,
        .pages = &.{},
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };
    const manifest1 = manifest_mod.Manifest{
        .position = test_Position{ .r = 50 },
        .checkpoint_id = 1,
        .picture = null,
        .pages = &.{},
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    const checkpoints = [_]test_CheckpointEntry{
        .{ .id = 0, .position = test_Position{ .r = 10 }, .manifest = &manifest0 },
        .{ .id = 1, .position = test_Position{ .r = 50 }, .manifest = &manifest1 },
    };

    const res = reroot.planReroot(allocator, 1, true, &checkpoints, &graph, &.{});
    try std.testing.expectError(reroot.Error.PinnedHistory, res);
}

test "reroot drops earlier history and correctly isolates unreachable objects" {
    const allocator = std.testing.allocator;

    const obj_unique_to_cp0 = test_ObjectId.compute("unique_to_cp0");
    const obj_shared_0_and_1 = test_ObjectId.compute("shared_0_and_1");
    const obj_unique_to_cp1 = test_ObjectId.compute("unique_to_cp1");

    // CP 0 (round 10) holds: obj_unique_to_cp0, obj_shared_0_and_1
    var pages0 = [_]manifest_mod.PageRef{
        .{ .space = .cpu0_sram, .page_index = 0, .object = obj_unique_to_cp0 },
        .{ .space = .cpu0_sram, .page_index = 1, .object = obj_shared_0_and_1 },
    };
    const manifest0 = manifest_mod.Manifest{
        .position = test_Position{ .r = 10 },
        .checkpoint_id = 0,
        .picture = null,
        .pages = &pages0,
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    // CP 1 (round 20 - NEW ROOT) holds: obj_shared_0_and_1, obj_unique_to_cp1
    var pages1 = [_]manifest_mod.PageRef{
        .{ .space = .cpu0_sram, .page_index = 1, .object = obj_shared_0_and_1 },
        .{ .space = .cpu0_sram, .page_index = 2, .object = obj_unique_to_cp1 },
    };
    const manifest1 = manifest_mod.Manifest{
        .position = test_Position{ .r = 20 },
        .checkpoint_id = 1,
        .picture = null,
        .pages = &pages1,
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    const checkpoints = [_]test_CheckpointEntry{
        .{ .id = 0, .position = test_Position{ .r = 10 }, .manifest = &manifest0 },
        .{ .id = 1, .position = test_Position{ .r = 20 }, .manifest = &manifest1 },
    };

    var plan = try reroot.planReroot(allocator, 1, true, &checkpoints, null, &.{});
    defer plan.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 1), plan.new_root_checkpoint);
    try std.testing.expectEqual(@as(u64, 20), plan.new_root_position.r);

    // CP 0 must be dropped
    try std.testing.expectEqual(@as(usize, 1), plan.dropped_checkpoints.len);
    try std.testing.expectEqual(@as(u32, 0), plan.dropped_checkpoints[0]);

    // Only obj_unique_to_cp0 should be unreachable!
    // obj_shared_0_and_1 is retained in CP 1, so it is NOT unreachable.
    try std.testing.expectEqual(@as(usize, 1), plan.unreachable_objects.len);
    try std.testing.expect(plan.unreachable_objects[0].eql(obj_unique_to_cp0));
}

test "reroot preserves child branches and their objects intact" {
    const allocator = std.testing.allocator;

    var graph = try branch_mod.BranchGraph.init(allocator);
    defer graph.deinit();

    // Branch 1 forks from Branch 0 at round 10
    const b1_id = try graph.addBranch(0, test_Position{ .branch = 0, .r = 10 }, .writes, 1000);
    var b1_node = graph.get(b1_id).?;
    b1_node.recorded_end = test_Position{ .branch = b1_id, .r = 30 };
    try graph.insertNode(b1_node);

    const obj_cp0 = test_ObjectId.compute("unique_cp0");
    const obj_b1 = test_ObjectId.compute("unique_b1");
    const obj_cp1 = test_ObjectId.compute("unique_cp1");

    var pages0 = [_]manifest_mod.PageRef{.{ .space = .cpu0_sram, .page_index = 0, .object = obj_cp0 }};
    const manifest0 = manifest_mod.Manifest{
        .position = test_Position{ .branch = 0, .r = 10 },
        .checkpoint_id = 0,
        .picture = null,
        .pages = &pages0,
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    var pages1 = [_]manifest_mod.PageRef{.{ .space = .cpu0_sram, .page_index = 1, .object = obj_cp1 }};
    const manifest1 = manifest_mod.Manifest{
        .position = test_Position{ .branch = 0, .r = 50 },
        .checkpoint_id = 1,
        .picture = null,
        .pages = &pages1,
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    var pages2 = [_]manifest_mod.PageRef{.{ .space = .cpu0_sram, .page_index = 2, .object = obj_b1 }};
    const manifest2 = manifest_mod.Manifest{
        .position = test_Position{ .branch = b1_id, .r = 20 },
        .checkpoint_id = 2,
        .picture = null,
        .pages = &pages2,
        .blobs = &.{},
        .root_hash = test_ObjectId.zero,
    };

    const checkpoints = [_]test_CheckpointEntry{
        .{ .id = 0, .position = test_Position{ .branch = 0, .r = 10 }, .manifest = &manifest0 },
        .{ .id = 1, .position = test_Position{ .branch = 0, .r = 50 }, .manifest = &manifest1 },
        .{ .id = 2, .position = test_Position{ .branch = b1_id, .r = 20 }, .manifest = &manifest2 },
    };

    // Re-root at Checkpoint 1 (round 50 on Branch 0)
    var plan = try reroot.planReroot(allocator, 1, true, &checkpoints, &graph, &.{});
    defer plan.deinit(allocator);

    // Only Checkpoint 0 should be dropped
    try std.testing.expectEqual(@as(usize, 1), plan.dropped_checkpoints.len);
    try std.testing.expectEqual(@as(u32, 0), plan.dropped_checkpoints[0]);

    // Checkpoint 2 on Branch 1 is preserved intact
    for (plan.dropped_checkpoints) |d| {
        try std.testing.expect(d != 2);
    }

    // Branch 1 is NOT dropped
    try std.testing.expectEqual(@as(usize, 0), plan.dropped_branches.len);

    // Branch 1's unique object is NOT unreachable
    try std.testing.expectEqual(@as(usize, 1), plan.unreachable_objects.len);
    try std.testing.expect(plan.unreachable_objects[0].eql(obj_cp0));
}
