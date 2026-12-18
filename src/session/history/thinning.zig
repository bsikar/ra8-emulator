//! Logarithmic and age-based checkpoint thinning.
//!
//! Thins checkpoints along an execution line using a logarithmic density curve
//! around the cursor (dense near the cursor, exponentially sparser away, like rr),
//! supplemented by age-based thinning.
//!
//! Invariants:
//!  - Never thins below max_replay_gap: the distance in rounds between any two
//!    adjacent surviving checkpoints never exceeds max_replay_gap.
//!  - Never drops a pinned bookmark's checkpoint.
//!  - Never drops a branch's fork-point base checkpoint needed to replay a child line.
//!  - Retains all checkpoint pictures attached to kept checkpoints.
const std = @import("std");

const branch_mod = @import("branch.zig");
const ObjectId = @import("object_id.zig").ObjectId;
const Position = @import("position.zig").Position;
const ra8_chip = @import("ra8_chip");
const test_object_id = @import("object_id.zig");

pub const CheckpointRef = struct {
    id: u32,
    position: Position,
    created_ns: u64 = 0,
    pinned: bool = false,
    fork_base: bool = false,
    picture: ?ObjectId = null,
};

pub const ThinningOptions = struct {
    max_replay_gap: u64,
    dense_window_rounds: u64 = 16,
    base_window_rounds: u64 = 32,
    now_ns: u64 = 0,
    age_threshold_ns: ?u64 = null,
    age_gap_multiplier: u32 = 2,
};

pub const ThinningPlan = struct {
    dropped_checkpoints: []u32,
    kept_checkpoints: []u32,
    kept_pictures: []ObjectId,

    pub fn deinit(self: *ThinningPlan, allocator: std.mem.Allocator) void {
        allocator.free(self.dropped_checkpoints);
        allocator.free(self.kept_checkpoints);
        allocator.free(self.kept_pictures);
        self.* = undefined;
    }
};

/// Calculates the target spacing between checkpoints at a given distance from the cursor.
pub fn calculateTargetGap(
    cp_round: u64,
    cursor_round: u64,
    created_ns: u64,
    options: ThinningOptions,
) u64 {
    const dist = if (cp_round > cursor_round) cp_round - cursor_round else cursor_round - cp_round;
    if (dist < options.dense_window_rounds) return 1;

    const span = dist - options.dense_window_rounds;
    const window = @max(@as(u64, 1), options.base_window_rounds);
    const tier = span / window;
    const shift = @min(tier, @as(u64, 16));
    var gap = @as(u64, 1) << @intCast(shift);

    if (options.age_threshold_ns) |thresh| {
        if (options.now_ns >= created_ns and (options.now_ns - created_ns) > thresh) {
            gap = std.math.mul(u64, gap, options.age_gap_multiplier) catch options.max_replay_gap;
        }
    }

    return @min(gap, options.max_replay_gap);
}

/// Marks fork-point base checkpoints for all children of line_branch in the branch graph.
pub fn markForkBases(checkpoints: []CheckpointRef, graph: *const branch_mod.BranchGraph) void {
    var it = graph.nodes.valueIterator();
    while (it.next()) |node| {
        if (node.id == branch_mod.root_branch_id) continue;
        var best_idx: ?usize = null;
        for (checkpoints, 0..) |cp, i| {
            if (cp.position.branch != node.parent) continue;
            if (branch_mod.scalarOrder(cp.position, node.fork_at) != .gt) {
                best_idx = i;
            }
        }
        if (best_idx) |idx| {
            checkpoints[idx].fork_base = true;
        }
    }
}

fn computeKeptMask(
    allocator: std.mem.Allocator,
    checkpoints: []const CheckpointRef,
    cursor: Position,
    options: ThinningOptions,
) ![]bool {
    var kept_mask = try allocator.alloc(bool, checkpoints.len);
    @memset(kept_mask, false);

    // Root (first) and end (last) checkpoints are always anchors
    kept_mask[0] = true;
    kept_mask[checkpoints.len - 1] = true;

    // Pin and fork-base checkpoints are mandatory survivors
    for (checkpoints, 0..) |cp, i| {
        if (cp.pinned or cp.fork_base) {
            kept_mask[i] = true;
        }
    }

    var last_kept_idx: usize = 0;
    for (checkpoints[1..], 1..) |cp, i| {
        if (kept_mask[i]) {
            last_kept_idx = i;
            continue;
        }

        const last_kept = checkpoints[last_kept_idx];
        const gap_from_last = if (cp.position.r > last_kept.position.r)
            cp.position.r - last_kept.position.r
        else
            0;

        const next_anchor_gap = if (i + 1 < checkpoints.len)
            checkpoints[i + 1].position.r - last_kept.position.r
        else
            gap_from_last;

        if (next_anchor_gap > options.max_replay_gap) {
            kept_mask[i] = true;
            last_kept_idx = i;
            continue;
        }

        const target_gap = calculateTargetGap(cp.position.r, cursor.r, cp.created_ns, options);
        if (gap_from_last >= target_gap) {
            kept_mask[i] = true;
            last_kept_idx = i;
        }
    }
    return kept_mask;
}

fn assemblePlan(
    allocator: std.mem.Allocator,
    checkpoints: []const CheckpointRef,
    kept_mask: []const bool,
) !ThinningPlan {
    var drop_count: usize = 0;
    var keep_count: usize = 0;
    var pic_count: usize = 0;

    for (checkpoints, 0..) |cp, i| {
        if (kept_mask[i]) {
            keep_count += 1;
            if (cp.picture != null) pic_count += 1;
        } else {
            drop_count += 1;
        }
    }

    const dropped = try allocator.alloc(u32, drop_count);
    errdefer allocator.free(dropped);
    const kept = try allocator.alloc(u32, keep_count);
    errdefer allocator.free(kept);
    const pictures = try allocator.alloc(ObjectId, pic_count);
    errdefer allocator.free(pictures);

    var d_idx: usize = 0;
    var k_idx: usize = 0;
    var p_idx: usize = 0;

    for (checkpoints, 0..) |cp, i| {
        if (kept_mask[i]) {
            kept[k_idx] = cp.id;
            k_idx += 1;
            if (cp.picture) |pic| {
                pictures[p_idx] = pic;
                p_idx += 1;
            }
        } else {
            dropped[d_idx] = cp.id;
            d_idx += 1;
        }
    }

    return .{
        .dropped_checkpoints = dropped,
        .kept_checkpoints = kept,
        .kept_pictures = pictures,
    };
}

/// Computes the thinning plan, selecting checkpoints to drop while guaranteeing
/// protections and the max_replay_gap boundary between survivors.
pub fn planThinning(
    allocator: std.mem.Allocator,
    checkpoints: []const CheckpointRef,
    cursor: Position,
    options: ThinningOptions,
) !ThinningPlan {
    if (checkpoints.len == 0) {
        return .{
            .dropped_checkpoints = try allocator.alloc(u32, 0),
            .kept_checkpoints = try allocator.alloc(u32, 0),
            .kept_pictures = try allocator.alloc(ObjectId, 0),
        };
    }

    const kept_mask = try computeKeptMask(allocator, checkpoints, cursor, options);
    defer allocator.free(kept_mask);

    return assemblePlan(allocator, checkpoints, kept_mask);
}

const test_self = @This();

const test_thinning = test_self;
const test_CheckpointRef = test_thinning.CheckpointRef;
const test_ThinningOptions = test_thinning.ThinningOptions;
const test_Position = ra8_chip.core.scheduler.Position;
const test_ObjectId = test_object_id.ObjectId;

test "thinning density shape keeps dense checkpoints near cursor and thins farther away" {
    const allocator = std.testing.allocator;

    // 51 checkpoints spaced 10 rounds apart: rounds 0, 10, 20, ... 500
    var checkpoints: [51]test_CheckpointRef = undefined;
    for (0..51) |i| {
        checkpoints[i] = .{
            .id = @intCast(i),
            .position = test_Position{ .r = @intCast(i * 10) },
        };
    }

    // Cursor positioned at round 250 (index 25)
    const cursor = test_Position{ .r = 250 };
    const options = test_ThinningOptions{
        .max_replay_gap = 80,
        .dense_window_rounds = 40, // [210..290] is dense window
        .base_window_rounds = 40,
    };

    var plan = try test_thinning.planThinning(allocator, &checkpoints, cursor, options);
    defer plan.deinit(allocator);

    // Near cursor: checkpoints at rounds 220, 230, 240, 250, 260, 270, 280 should all be kept
    for (22..29) |i| {
        var found = false;
        for (plan.kept_checkpoints) |k| {
            if (k == i) {
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }

    // Far from cursor: at least some checkpoints must be dropped
    try std.testing.expect(plan.dropped_checkpoints.len > 0);
}

test "thinning pins and pictures are never evicted" {
    const allocator = std.testing.allocator;

    var checkpoints: [20]test_CheckpointRef = undefined;
    for (0..20) |i| {
        checkpoints[i] = .{
            .id = @intCast(i),
            .position = test_Position{ .r = @intCast(i * 10) },
        };
    }

    // Pin checkpoint 3 (round 30), which sits far from cursor (round 180)
    checkpoints[3].pinned = true;
    const pic_id = test_ObjectId.compute("bookmark_pic_3");
    checkpoints[3].picture = pic_id;

    const cursor = test_Position{ .r = 180 };
    const options = test_ThinningOptions{
        .max_replay_gap = 100,
        .dense_window_rounds = 20,
        .base_window_rounds = 20,
    };

    var plan = try test_thinning.planThinning(allocator, &checkpoints, cursor, options);
    defer plan.deinit(allocator);

    // Verify pinned checkpoint 3 was kept
    var pinned_kept = false;
    for (plan.kept_checkpoints) |k| {
        if (k == 3) pinned_kept = true;
    }
    try std.testing.expect(pinned_kept);

    // Verify pinned checkpoint is never in dropped list
    for (plan.dropped_checkpoints) |d| {
        try std.testing.expect(d != 3);
    }

    // Verify its picture was preserved in kept_pictures
    var pic_found = false;
    for (plan.kept_pictures) |pic| {
        if (pic.eql(pic_id)) pic_found = true;
    }
    try std.testing.expect(pic_found);
}

test "thinning never exceeds max_replay_gap between surviving checkpoints" {
    const allocator = std.testing.allocator;

    var checkpoints: [100]test_CheckpointRef = undefined;
    for (0..100) |i| {
        checkpoints[i] = .{
            .id = @intCast(i),
            .position = test_Position{ .r = @intCast(i * 10) },
        };
    }

    const cursor = test_Position{ .r = 0 };
    const max_gap: u64 = 50;
    const options = test_ThinningOptions{
        .max_replay_gap = max_gap,
        .dense_window_rounds = 10,
        .base_window_rounds = 10,
    };

    var plan = try test_thinning.planThinning(allocator, &checkpoints, cursor, options);
    defer plan.deinit(allocator);

    try std.testing.expect(plan.kept_checkpoints.len >= 2);

    // Verify distance between adjacent surviving checkpoints never exceeds max_replay_gap
    for (0..plan.kept_checkpoints.len - 1) |i| {
        const id_a = plan.kept_checkpoints[i];
        const id_b = plan.kept_checkpoints[i + 1];
        const r_a = checkpoints[id_a].position.r;
        const r_b = checkpoints[id_b].position.r;
        try std.testing.expect(r_b > r_a);
        const gap = r_b - r_a;
        try std.testing.expect(gap <= max_gap);
    }
}

test "thinning markForkBases marks parent line and ignores unrelated branch forks" {
    const allocator = std.testing.allocator;

    var graph = try branch_mod.BranchGraph.init(allocator);
    defer graph.deinit();

    // Branch 1 forks from root Branch 0 at round 50
    const b1_fork = test_Position{ .branch = 0, .r = 50 };
    const b1 = try graph.addBranch(0, b1_fork, .writes, 1000);

    // Branch 2 forks from Branch 1 at round 500 (unrelated to Branch 0 points)
    const b2_fork = test_Position{ .branch = b1, .r = 500 };
    _ = try graph.addBranch(b1, b2_fork, .writes, 2000);

    var checkpoints: [30]test_CheckpointRef = undefined;
    for (0..30) |i| {
        checkpoints[i] = .{
            .id = @intCast(i),
            .position = test_Position{ .branch = 0, .r = @intCast(i * 10) },
        };
    }

    // Call markForkBases directly
    test_thinning.markForkBases(&checkpoints, &graph);

    // Checkpoint 5 (r = 50 on Branch 0) must be marked as fork_base for Branch 1
    try std.testing.expect(checkpoints[5].fork_base);

    // Checkpoint 29 (r = 290 on Branch 0) must NOT be marked for Branch 2's fork at 500
    try std.testing.expect(!checkpoints[29].fork_base);

    // Assert only checkpoint 5 was marked
    for (checkpoints, 0..) |cp, idx| {
        if (idx == 5) {
            try std.testing.expect(cp.fork_base);
        } else {
            try std.testing.expect(!cp.fork_base);
        }
    }

    const cursor = test_Position{ .branch = 0, .r = 250 };
    const options = test_ThinningOptions{
        .max_replay_gap = 100,
        .dense_window_rounds = 20,
        .base_window_rounds = 20,
    };

    var plan = try test_thinning.planThinning(allocator, &checkpoints, cursor, options);
    defer plan.deinit(allocator);

    var fork_base_kept = false;
    for (plan.kept_checkpoints) |k| {
        if (k == 5) fork_base_kept = true;
    }
    try std.testing.expect(fork_base_kept);

    for (plan.dropped_checkpoints) |d| {
        try std.testing.expect(d != 5);
    }
}
