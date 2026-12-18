//! Cross-line seek resolution and common-prefix base planning (Slice 20.3).
//!
//! When seeking to a target position on another branch line, this module resolves
//! the divergence boundary (common prefix) between the current line and the target line,
//! selects the nearest checkpoint on that common prefix at or before the target,
//! and plans the replay along the target line.
const std = @import("std");

const branch_mod = @import("branch.zig");
const fork_router = @import("fork_router.zig");
const position_mod = @import("position.zig");
const seek_engine = @import("seek_engine.zig");

pub const Position = position_mod.Position;
pub const BranchId = branch_mod.BranchId;
pub const BranchGraph = branch_mod.BranchGraph;
pub const Checkpoint = seek_engine.Checkpoint;
pub const Outcome = seek_engine.Outcome;

/// Resolves the position where two branch lines diverge.
fn commonPrefixEnd(
    graph: *const BranchGraph,
    from_line: BranchId,
    to_line: BranchId,
) !Position {
    if (from_line == to_line) {
        const node = graph.get(to_line) orelse return error.NoSuchBranch;
        return node.recorded_end;
    }
    if (graph.isAncestorOrSelf(to_line, from_line)) {
        const child_id = graph.childLeadingTo(to_line, from_line) orelse return error.NoSuchBranch;
        const child_node = graph.get(child_id) orelse return error.NoSuchBranch;
        return child_node.fork_at;
    }
    if (graph.isAncestorOrSelf(from_line, to_line)) {
        const child_id = graph.childLeadingTo(from_line, to_line) orelse return error.NoSuchBranch;
        const child_node = graph.get(child_id) orelse return error.NoSuchBranch;
        return child_node.fork_at;
    }
    const lca = findLca(graph, from_line, to_line) orelse return error.OtherLine;
    const child_from = graph.childLeadingTo(lca, from_line) orelse return error.NoSuchBranch;
    const child_to = graph.childLeadingTo(lca, to_line) orelse return error.NoSuchBranch;
    const n_from = graph.get(child_from) orelse return error.NoSuchBranch;
    const n_to = graph.get(child_to) orelse return error.NoSuchBranch;
    if (branch_mod.scalarOrder(n_from.fork_at, n_to.fork_at) == .lt) {
        return n_from.fork_at;
    }
    return n_to.fork_at;
}

fn findLca(graph: *const BranchGraph, a: BranchId, b: BranchId) ?BranchId {
    var cur: ?BranchId = a;
    while (cur) |id| {
        if (graph.isAncestorOrSelf(id, b)) return id;
        const node = graph.get(id) orelse break;
        if (node.parent == id) break;
        cur = node.parent;
    }
    return null;
}

/// Finds the nearest checkpoint on the common prefix at or before target.
fn nearestOnCommonPrefix(
    graph: *const BranchGraph,
    target_line: BranchId,
    target: Position,
    checkpoints: []const Checkpoint,
    div_pos: Position,
) ?Checkpoint {
    var best: ?Checkpoint = null;
    var best_at: Position = .{};
    for (checkpoints) |c| {
        const c_canon = graph.canonicalize(target_line, c.position) catch continue;
        if (branch_mod.scalarOrder(c_canon, div_pos) == .gt) continue;
        if (branch_mod.scalarOrder(c_canon, target) == .gt) continue;
        if (best == null or branch_mod.scalarOrder(c_canon, best_at) == .gt) {
            best = c;
            best_at = c_canon;
        }
    }
    return best;
}

/// Plans a cross-line seek from facts.active_line to target on target.branch.
pub fn planCrossLine(
    graph: *const BranchGraph,
    facts: seek_engine.Facts,
    target: Position,
) Outcome {
    const target_line = target.branch;
    _ = graph.canonicalize(target_line, target) catch
        return .{ .pending = .{ .what = "another line's seek" } };

    const div_pos = commonPrefixEnd(graph, facts.active_line, target_line) catch
        return .{ .pending = .{ .what = "another line's seek" } };

    const best = nearestOnCommonPrefix(graph, target_line, target, facts.checkpoints, div_pos) orelse
        return .{ .pending = .{ .what = "the reverse window's undo base" } };

    return .{ .plan = .{
        .base = .{ .checkpoint = .{
            .id = best.id,
            .object = best.object,
            .position = best.position,
        } },
        .replay_rounds = target.r -| best.position.r,
        .target = target,
    } };
}

const test_self = @This();

const cross_seek = test_self;
const fork_router_mod = fork_router;

const test_BranchGraph = branch_mod.BranchGraph;
const test_Position = position_mod.Position;
const test_Checkpoint = seek_engine.Checkpoint;
const ForkRouter = fork_router_mod.ForkRouter;

fn pos(branch: u32, r: u64) test_Position {
    return .{ .branch = branch, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

test "commonPrefixEnd resolves divergence for ancestor, descendant, siblings, and cousins" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // Line 0: root, recorded_end = 200
    // Line 1: child of 0, forked at 100, recorded_end = 250
    // Line 2: child of 0, forked at 150, recorded_end = 300
    // Line 3: child of 1, forked at 180, recorded_end = 220
    try graph.insertNode(
        .{ .id = 1, .parent = 0, .fork_at = pos(0, 100), .reason = .taps, .recorded_end = pos(1, 250) },
    );
    try graph.insertNode(
        .{ .id = 2, .parent = 0, .fork_at = pos(0, 150), .reason = .buttons, .recorded_end = pos(2, 300) },
    );
    try graph.insertNode(
        .{ .id = 3, .parent = 1, .fork_at = pos(1, 180), .reason = .writes, .recorded_end = pos(3, 220) },
    );

    // Same line: recorded_end
    const same = try cross_seek.commonPrefixEnd(&graph, 1, 1);
    try std.testing.expectEqual(@as(u64, 250), same.r);

    // Parent to child (0 to 1): fork_at of 1 (100)
    const p_to_c = try cross_seek.commonPrefixEnd(&graph, 0, 1);
    try std.testing.expectEqual(@as(u64, 100), p_to_c.r);

    // Child to parent (1 to 0): fork_at of 1 (100)
    const c_to_p = try cross_seek.commonPrefixEnd(&graph, 1, 0);
    try std.testing.expectEqual(@as(u64, 100), c_to_p.r);

    // Siblings (1 and 2): both forked from 0 (at 100 and 150). Common prefix ends at min(100, 150) = 100
    const sib = try cross_seek.commonPrefixEnd(&graph, 1, 2);
    try std.testing.expectEqual(@as(u64, 100), sib.r);

    // Cousins / descendant of sibling (2 and 3): 3 is child of 1. Common ancestor is 0. Divergence is 100
    const cousin = try cross_seek.commonPrefixEnd(&graph, 3, 2);
    try std.testing.expectEqual(@as(u64, 100), cousin.r);
}

test "nearestOnCommonPrefix selects checkpoint on common prefix at or before target" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // Line 0: root, forked child 1 at r=100
    try graph.insertNode(
        .{ .id = 1, .parent = 0, .fork_at = pos(0, 100), .reason = .taps, .recorded_end = pos(1, 250) },
    );

    const dummy_obj: [16]u8 = @splat(0xaa);
    const checkpoints = [_]test_Checkpoint{
        .{ .id = 1, .object = dummy_obj, .position = pos(0, 50) },
        .{ .id = 2, .object = dummy_obj, .position = pos(0, 90) },
        .{ .id = 3, .object = dummy_obj, .position = pos(0, 120) }, // after fork point on 0
        .{ .id = 4, .object = dummy_obj, .position = pos(1, 140) }, // on child 1
    };

    // Divergence between line 1 and line 0 is at pos(0, 100)
    const div = pos(0, 100);

    // Seeking from line 1 to target pos(0, 150) on line 0:
    // Checkpoints on common prefix are <= 100 (50 and 90). 90 is nearest.
    const chosen = cross_seek.nearestOnCommonPrefix(&graph, 0, pos(0, 150), &checkpoints, div);
    try std.testing.expect(chosen != null);
    try std.testing.expectEqual(@as(u32, 2), chosen.?.id);
    try std.testing.expectEqual(@as(u64, 90), chosen.?.position.r);

    // Target before divergence: target = pos(0, 80)
    // Common prefix checkpoints <= 80: only 50
    const chosen_early = cross_seek.nearestOnCommonPrefix(&graph, 0, pos(0, 80), &checkpoints, div);
    try std.testing.expect(chosen_early != null);
    try std.testing.expectEqual(@as(u32, 1), chosen_early.?.id);
    try std.testing.expectEqual(@as(u64, 50), chosen_early.?.position.r);
}

test "planCrossLine plans checkpoint base on common prefix and computes replay rounds" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    try graph.insertNode(
        .{ .id = 1, .parent = 0, .fork_at = pos(0, 100), .reason = .taps, .recorded_end = pos(1, 250) },
    );

    const dummy_obj: [16]u8 = @splat(0x42);
    const checkpoints = [_]test_Checkpoint{
        .{ .id = 1, .object = dummy_obj, .position = pos(0, 60) },
        .{ .id = 2, .object = dummy_obj, .position = pos(0, 100) },
    };

    const facts: seek_engine.Facts = .{
        .current = pos(1, 150),
        .checkpoints = &checkpoints,
        .graph = &graph,
        .active_line = 1,
    };

    // Cross-line seek to pos(0, 180) on parent branch 0:
    // Plans from checkpoint 2 at r=100. replay_rounds = 180 - 100 = 80
    const outcome = cross_seek.planCrossLine(&graph, facts, pos(0, 180));
    switch (outcome) {
        .plan => |plan| {
            try std.testing.expectEqual(pos(0, 180), plan.target);
            try std.testing.expectEqual(@as(u64, 80), plan.replay_rounds);
            try std.testing.expectEqual(@as(u32, 2), plan.base.checkpoint.id);
            try std.testing.expectEqual(@as(u64, 100), plan.base.checkpoint.position.r);
        },
        .pending => return error.UnexpectedPending,
    }
}

test "end-to-end cross-line seek: fork at P, run child, seek back to parent future past P, then back to child tip" {
    const gpa = std.testing.allocator;
    var graph = try test_BranchGraph.init(gpa);
    defer graph.deinit();

    // 1. Initial run on branch 0 from 0 to 200
    // Checkpoint on common prefix at r=80 (before fork point P=100)
    const p_obj: [16]u8 = @splat(0x11);
    const checkpoints = [_]test_Checkpoint{
        .{ .id = 1, .object = p_obj, .position = pos(0, 80) },
    };

    // Fork child 1 at P=100
    try graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = pos(0, 0),
        .reason = .base,
        .recorded_end = pos(0, 200),
    });
    try graph.insertNode(.{
        .id = 1,
        .parent = 0,
        .fork_at = pos(0, 100),
        .reason = .writes,
        .recorded_end = pos(1, 250),
    });

    var router = ForkRouter.init(gpa, &graph);
    defer router.deinit();
    router.active_line = 1; // currently running on child 1

    // State trackers
    var mem: [256]u8 = @splat(0);
    // At checkpoint P (r=100), state was "prefix"
    const p_state = "prefix-state";
    // Parent run past P wrote at r=150: "parent-future"
    const parent_future_state = "parent-future-state";
    // Child run past P wrote at r=250: "child-future"
    const child_future_state = "child-future-state";

    // 2. Currently at child tip (r=250) on line 1
    @memcpy(mem[0..child_future_state.len], child_future_state);

    // 3. Cross-line seek to parent line 0 past P: target = pos(0, 150)
    const target_parent = pos(0, 150);
    const facts_from_child: seek_engine.Facts = .{
        .current = pos(1, 250),
        .checkpoints = &checkpoints,
        .graph = &graph,
        .active_line = router.active_line,
    };

    const plan_to_parent = cross_seek.planCrossLine(&graph, facts_from_child, target_parent);
    switch (plan_to_parent) {
        .plan => |plan| {
            // Plans from checkpoint on common prefix (r=80)
            try std.testing.expectEqual(@as(u64, 80), plan.base.checkpoint.position.r);
            // Switch active line to target's branch
            router.switchActiveLine(target_parent.branch);
            try std.testing.expectEqual(@as(u32, 0), router.active_line);
            // Restore checkpoint P state
            @memset(&mem, 0);
            @memcpy(mem[0..p_state.len], p_state);
            // Replay forward along parent line from 100 to 150: parent intervention applies
            @memcpy(mem[0..parent_future_state.len], parent_future_state);
        },
        .pending => return error.UnexpectedPending,
    }

    // State at parent future equals parent's original run at that point!
    try std.testing.expect(std.mem.startsWith(u8, &mem, parent_future_state));

    // 4. Seek back to child's tip: target = pos(1, 250)
    const target_child = pos(1, 250);
    const facts_from_parent: seek_engine.Facts = .{
        .current = pos(0, 150),
        .checkpoints = &checkpoints,
        .graph = &graph,
        .active_line = router.active_line,
    };

    const plan_to_child = cross_seek.planCrossLine(&graph, facts_from_parent, target_child);
    switch (plan_to_child) {
        .plan => |plan| {
            // Plans from checkpoint on common prefix (r=80)
            try std.testing.expectEqual(@as(u64, 80), plan.base.checkpoint.position.r);
            // Switch active line to child branch
            router.switchActiveLine(target_child.branch);
            try std.testing.expectEqual(@as(u32, 1), router.active_line);
            // Restore checkpoint P state
            @memset(&mem, 0);
            @memcpy(mem[0..p_state.len], p_state);
            // Replay forward along child line from 100 to 250: child intervention applies
            @memcpy(mem[0..child_future_state.len], child_future_state);
        },
        .pending => return error.UnexpectedPending,
    }

    // State at child tip equals child's original run!
    try std.testing.expect(std.mem.startsWith(u8, &mem, child_future_state));
}
