//! The seek engine's base selection (unit 17): from one typed target, the
//! cheapest place a replay starts from.
//!
//! The design's three candidates are the reverse window's redo/undo base
//! (unit 21), the live cursor's state, and the nearest checkpoint at or
//! before the target on the line. This file plans from the two that exist:
//! the window is not a candidate yet, so a backward seek with no checkpoint
//! at or before the target is a pending outcome naming exactly that, never
//! a plan from something that does not exist. The same honesty covers the
//! target kinds whose resolution needs an index that has not landed: a
//! pending outcome names the missing index, and nothing is invented.
//!
//! Cost is the replay's round distance, the span a replay actually runs;
//! when the live state and the best checkpoint tie, the live state wins,
//! because it needs no object loaded and no digest checked.
const std = @import("std");

const bisect = @import("value_bisect.zig");
const branch_mod = @import("branch.zig");
const cross_seek = @import("cross_seek.zig");
const nav_index = @import("nav_index.zig");
const position_mod = @import("position.zig");
const ra8_chip = @import("ra8_chip");
const seek_target = @import("seek_target.zig");

pub const Position = position_mod.Position;
pub const BranchGraph = branch_mod.BranchGraph;
pub const BranchId = branch_mod.BranchId;
pub const NavIndex = nav_index.NavIndex;

/// One checkpoint the committed log names, as the base-selection index
/// reads it: where it sits on its line, which checkpoint id it carries,
/// and which saved object pins its state (the record body's raw 16 bytes;
/// the object space files carry those as their 32-hex name).
pub const Checkpoint = struct {
    position: Position,
    id: u32,
    object: [16]u8,
    touched: ?*const bisect.Touched = null,
};

pub const WindowFacts = struct {
    start: Position,
    end: Position,
    at: Position,
    line: ?BranchId = null,
    slots: u64 = 0,
};

/// What the caller holds about the live run: the cursor's position and
/// every checkpoint the committed log names, any order.
pub const Facts = struct {
    current: Position,
    checkpoints: []const Checkpoint,
    graph: ?*const BranchGraph = null,
    active_line: BranchId = branch_mod.root_branch_id,
    window: ?WindowFacts = null,
    nav: ?*const NavIndex = null,
};

/// A target this engine cannot plan yet, and why. The transport reports
/// the reason as the capability still to land.
pub const Pending = struct {
    what: []const u8,
};

/// The chosen base and what replaying it to the target costs.
pub const Plan = struct {
    base: Base,
    /// Rounds between the base and the target; zero when the base is
    /// already there.
    replay_rounds: u64,
    /// Landing position of the seek.
    target: Position = .{ .branch = 0, .r = 0, .phase = .board, .o = 0 },
};

pub const WindowDirection = enum { undo, redo };

pub const Base = union(enum) {
    /// The live cursor's state, replayed forward to the target.
    current,
    /// A checkpoint at or before the target, replayed forward from its
    /// saved object.
    checkpoint: struct {
        id: u32,
        object: [16]u8,
        position: Position,
        touched: ?*const bisect.Touched = null,
    },
    /// The reverse window's redo/undo base.
    window: struct {
        position: Position,
        dir: WindowDirection,
        slots: u64 = 0,
    },
};

pub const Outcome = union(enum) {
    plan: Plan,
    pending: Pending,
};

fn factsCmp(ctx: ?*const anyopaque, a: Position, b: Position) std.math.Order {
    if (ctx) |ptr| {
        const facts: *const Facts = @ptrCast(@alignCast(ptr));
        if (facts.graph) |graph| {
            return graph.compareOnLine(facts.active_line, a, b) catch position_mod.compare(a, b) catch .eq;
        }
    }
    return position_mod.compare(a, b) catch .eq;
}

/// Plans one seek. Target forms resolve through available indexes or facts.
pub fn plan(target: seek_target.Target, facts: Facts) Outcome {
    switch (target) {
        .position => |pt| return planPosition(pt.position, facts),
        .time => return .{ .pending = .{ .what = "the virtual-time index" } },
        .percent => return .{ .pending = .{ .what = "the virtual-time index" } },
        .frame => |fr| {
            const nav = facts.nav orelse return .{ .pending = .{ .what = "the frame index" } };
            const maybe_pos: ?Position = switch (fr) {
                .index => |idx| nav.getFrame(idx),
                .prev => nav.prevFrame(facts.current, &facts, factsCmp),
                .next => nav.nextFrame(facts.current, &facts, factsCmp),
            };
            if (maybe_pos) |pos| return planPosition(pos, facts);
            return .{ .pending = .{ .what = "the frame index" } };
        },
        .iteration => |it| {
            const nav = facts.nav orelse return .{ .pending = .{ .what = "the round-boundary index" } };
            if (nav.getIteration(it.n)) |pos| return planPosition(pos, facts);
            return .{ .pending = .{ .what = "the round-boundary index" } };
        },
        .bookmark => |bm| {
            const nav = facts.nav orelse return .{ .pending = .{ .what = "bookmark storage" } };
            if (nav.getBookmark(bm.name)) |pos| return planPosition(pos, facts);
            if (nav.getMarkerArrival(bm.name, 1)) |pos| return planPosition(pos, facts);
            return .{ .pending = .{ .what = "bookmark storage" } };
        },
        .step => |st| {
            const nav = facts.nav orelse return .{ .pending = .{ .what = "the navigation index" } };
            if (nav.stepFrom(st.kind, st.dir, facts.current, &facts, factsCmp)) |pos| return planPosition(pos, facts);
            return .{ .pending = .{ .what = "the navigation index" } };
        },
        .marker => |mk| {
            const nav = facts.nav orelse return .{ .pending = .{ .what = "the arrival index" } };
            if (nav.getMarkerArrival(mk.name, mk.nth)) |pos| return planPosition(pos, facts);
            return .{ .pending = .{ .what = "the arrival index" } };
        },
        .point => |pt| {
            const nav = facts.nav orelse return .{ .pending = .{ .what = "the arrival index" } };
            if (nav.getPointArrival(pt.address, pt.nth)) |pos| return planPosition(pos, facts);
            return .{ .pending = .{ .what = "the arrival index" } };
        },
    }
}

const WindowCover = struct {
    dir: WindowDirection,
    rounds: u64,
    slots: u64,
};

fn windowCovers(facts: Facts, target: Position) ?WindowCover {
    const win = facts.window orelse return null;
    if (facts.graph) |graph| {
        if (win.line) |wl| {
            if (wl != facts.active_line) return null;
        }
        const target_canon = graph.canonicalize(facts.active_line, target) catch return null;
        const win_start = graph.canonicalize(facts.active_line, win.start) catch return null;
        const win_end = graph.canonicalize(facts.active_line, win.end) catch return null;
        const win_at = graph.canonicalize(facts.active_line, win.at) catch return null;
        if (branch_mod.scalarOrder(target_canon, win_start) == .lt) return null;
        if (branch_mod.scalarOrder(target_canon, win_end) == .gt) return null;
        const ord = branch_mod.scalarOrder(target_canon, win_at);
        const dir: WindowDirection = if (ord == .lt) .undo else .redo;
        const rounds = if (ord == .lt) win_at.r -| target_canon.r else target_canon.r -| win_at.r;
        return .{ .dir = dir, .rounds = rounds, .slots = win.slots };
    }
    if (win.line) |wl| {
        if (target.branch != wl) return null;
    } else if (target.branch != win.start.branch) {
        return null;
    }
    const cmp_start = position_mod.compare(target, win.start) catch return null;
    if (cmp_start == .lt) return null;
    const cmp_end = position_mod.compare(target, win.end) catch return null;
    if (cmp_end == .gt) return null;
    const ord = position_mod.compare(target, win.at) catch return null;
    const dir: WindowDirection = if (ord == .lt) .undo else .redo;
    const rounds = if (ord == .lt) win.at.r -| target.r else target.r -| win.at.r;
    return .{ .dir = dir, .rounds = rounds, .slots = win.slots };
}

fn windowPlan(win: WindowCover, target: Position) Outcome {
    return .{
        .plan = .{
            .base = .{ .window = .{
                .position = target,
                .dir = win.dir,
                .slots = win.slots,
            } },
            .replay_rounds = win.rounds,
            .target = target,
        },
    };
}

fn planPosition(target: Position, facts: Facts) Outcome {
    if (facts.graph) |graph| {
        if (graph.canonicalize(facts.active_line, target)) |target_canon| {
            const canon_current = graph.canonicalize(facts.active_line, facts.current) catch facts.current;
            const order = branch_mod.scalarOrder(target_canon, canon_current);
            if (order == .eq) return .{ .plan = .{ .base = .current, .replay_rounds = 0, .target = target } };
            if (windowCovers(facts, target)) |win| return windowPlan(win, target);
            const best = nearestOnLine(graph, facts.active_line, target, facts.checkpoints);
            if (order == .gt) {
                const live_rounds = target.r -| facts.current.r;
                if (best == null or live_rounds <= target.r -| best.?.position.r) {
                    return .{ .plan = .{ .base = .current, .replay_rounds = live_rounds, .target = target } };
                }
                return checkpointPlan(best.?, target);
            }
            const chosen = best orelse return .{ .pending = .{ .what = "the reverse window's undo base" } };
            return checkpointPlan(chosen, target);
        } else |_| {
            return cross_seek.planCrossLine(graph, facts, target);
        }
    }
    const order = position_mod.compare(target, facts.current) catch
        return .{ .pending = .{ .what = "another line's seek" } };
    if (order == .eq) return .{ .plan = .{ .base = .current, .replay_rounds = 0, .target = target } };
    if (windowCovers(facts, target)) |win| return windowPlan(win, target);
    const best = nearestAtOrBefore(target, facts.checkpoints);
    if (order == .gt) {
        // Forward: the live cursor is a candidate too, and the tie goes
        // to it. With no checkpoint the cursor is the only base.
        const live_rounds = target.r - facts.current.r;
        if (best == null or live_rounds <= target.r - best.?.position.r) {
            return .{ .plan = .{ .base = .current, .replay_rounds = live_rounds, .target = target } };
        }
        return checkpointPlan(best.?, target);
    }
    // Backward: the cursor cannot go back, so the plan replays forward
    // from a checkpoint; with none, the only base is the reverse
    // window's undo, which is still to land.
    const chosen = best orelse return .{ .pending = .{ .what = "the reverse window's undo base" } };
    return checkpointPlan(chosen, target);
}

/// Plans a backward step's base: the checkpoint at or before the
/// cursor, the one place a forward replay reaches both the cursor and
/// every stop before it. The cursor itself is never a backward step's
/// base, so with no checkpoint there the outcome stays pending naming
/// the reverse window's undo base (unit 21).
pub fn backBase(cursor: Position, facts: Facts) Outcome {
    if (windowCovers(facts, cursor)) |win| {
        const at_start = if (facts.graph) |graph| blk: {
            const c_canon = graph.canonicalize(facts.active_line, cursor) catch break :blk false;
            const s_canon = graph.canonicalize(facts.active_line, facts.window.?.start) catch break :blk false;
            break :blk branch_mod.scalarOrder(c_canon, s_canon) == .eq;
        } else (position_mod.compare(cursor, facts.window.?.start) catch .gt) == .eq;
        if (!at_start) {
            return .{ .plan = .{
                .base = .{ .window = .{
                    .position = cursor,
                    .dir = .undo,
                    .slots = 1,
                } },
                .replay_rounds = win.rounds,
            } };
        }
    }
    const best = if (facts.graph) |graph|
        nearestOnLine(graph, facts.active_line, cursor, facts.checkpoints)
    else
        nearestAtOrBefore(cursor, facts.checkpoints);
    const chosen = best orelse
        return .{ .pending = .{ .what = "the reverse window's undo base" } };
    return checkpointPlan(chosen, cursor);
}

fn nearestOnLine(
    graph: *const branch_mod.BranchGraph,
    active_line: branch_mod.BranchId,
    target: Position,
    checkpoints: []const Checkpoint,
) ?Checkpoint {
    var best: ?Checkpoint = null;
    var best_at: Position = .{};
    const target_canon = graph.canonicalize(active_line, target) catch return null;
    for (checkpoints) |c| {
        const c_canon = graph.canonicalize(active_line, c.position) catch continue;
        if (branch_mod.scalarOrder(c_canon, target_canon) == .gt) continue;
        if (best == null or branch_mod.scalarOrder(c_canon, best_at) == .gt) {
            best = c;
            best_at = c_canon;
        }
    }
    return best;
}

/// Plans a backward step's base when the machine has never stopped:
/// the cursor sits at or before every checkpoint, so the earliest one
/// is both base and landing, and the step settles with history_start.
pub fn backBaseAtStart(facts: Facts) Outcome {
    var best: ?Checkpoint = null;
    for (facts.checkpoints) |c| {
        const better = best == null or c.position.r < best.?.position.r;
        if (better) best = c;
    }
    const chosen = best orelse
        return .{ .pending = .{ .what = "the reverse window's undo base" } };
    return checkpointPlan(chosen, chosen.position);
}

fn checkpointPlan(chosen: Checkpoint, target: Position) Outcome {
    return .{ .plan = .{
        .base = .{ .checkpoint = .{
            .id = chosen.id,
            .object = chosen.object,
            .position = chosen.position,
            .touched = chosen.touched,
        } },
        .replay_rounds = target.r - chosen.position.r,
        .target = target,
    } };
}

/// The nearest checkpoint at or before the target on the target's line.
/// Checkpoints on another line are skipped, not errors: the base index
/// holds every line's checkpoints, and a seek plans only its own.
fn nearestAtOrBefore(target: Position, checkpoints: []const Checkpoint) ?Checkpoint {
    var best: ?Checkpoint = null;
    for (checkpoints) |c| {
        const before = position_mod.compare(c.position, target) catch continue;
        if (before == .gt) continue;
        const better = best == null or c.position.r > best.?.position.r;
        if (better) best = c;
    }
    return best;
}

// --- tests ---

const test_self = @This();

const test_engine = test_self;
const target_mod = seek_target;
const scheduler = ra8_chip.core.scheduler;

const Pos = scheduler.Position;

fn test_pos(branch: u32, r: u64) Pos {
    return .{ .branch = branch, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

fn ckpt(branch: u32, r: u64, id: u32) test_engine.Checkpoint {
    return .{
        .position = test_pos(branch, r),
        .id = id,
        .object = [_]u8{
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
            0xAB,
        },
    };
}

test "seek engine plans frame target when nav index is provided" {
    const allocator = std.testing.allocator;
    var nav = nav_index.NavIndex.init(allocator);
    defer nav.deinit();

    _ = try nav.addFrame(test_pos(0, 50), 50_000);
    _ = try nav.addFrame(test_pos(0, 100), 100_000);
    _ = try nav.addFrame(test_pos(0, 150), 150_000);

    const facts: test_engine.Facts = .{
        .current = test_pos(0, 20),
        .checkpoints = &[_]test_engine.Checkpoint{ ckpt(0, 40, 1), ckpt(0, 80, 2) },
        .nav = &nav,
    };

    // frame 1 -> position at round 100
    const target = try target_mod.parse("frame 1");
    const outcome = test_engine.plan(target, facts);
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqual(test_pos(0, 100), outcome.plan.target);
    try std.testing.expectEqualStrings("checkpoint", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u32, 2), outcome.plan.base.checkpoint.id);
    try std.testing.expectEqual(@as(u64, 20), outcome.plan.replay_rounds);
}

test "seek engine plans iteration target when nav index is provided" {
    const allocator = std.testing.allocator;
    var nav = nav_index.NavIndex.init(allocator);
    defer nav.deinit();

    _ = try nav.addIteration(test_pos(0, 30));
    _ = try nav.addIteration(test_pos(0, 60));

    const facts: test_engine.Facts = .{
        .current = test_pos(0, 10),
        .checkpoints = &[_]test_engine.Checkpoint{ckpt(0, 20, 5)},
        .nav = &nav,
    };

    const target = try target_mod.parse("iter 2");
    const outcome = test_engine.plan(target, facts);
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqual(test_pos(0, 60), outcome.plan.target);
    try std.testing.expectEqualStrings("checkpoint", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u32, 5), outcome.plan.base.checkpoint.id);
    try std.testing.expectEqual(@as(u64, 40), outcome.plan.replay_rounds);
}

test "seek engine plans point arrival and bookmark targets" {
    const allocator = std.testing.allocator;
    var nav = nav_index.NavIndex.init(allocator);
    defer nav.deinit();

    _ = try nav.addMarkerArrival("m1", 0x0800_1000, test_pos(0, 25));
    _ = try nav.addMarkerArrival("m1", 0x0800_1000, test_pos(0, 75));
    try nav.setBookmark("loop_top", test_pos(0, 75));

    const facts: test_engine.Facts = .{
        .current = test_pos(0, 10),
        .checkpoints = &[_]test_engine.Checkpoint{},
        .nav = &nav,
    };

    // Point arrival: arrival 2 0x08001000 -> round 75
    const pt_target = try target_mod.parse("arrival 2 0x08001000");
    const pt_outcome = test_engine.plan(pt_target, facts);
    try std.testing.expectEqualStrings("plan", @tagName(pt_outcome));
    try std.testing.expectEqual(test_pos(0, 75), pt_outcome.plan.target);
    try std.testing.expectEqualStrings("current", @tagName(pt_outcome.plan.base));
    try std.testing.expectEqual(@as(u64, 65), pt_outcome.plan.replay_rounds);

    // Bookmark: bm loop_top -> round 75
    const bm_target = try target_mod.parse("bm loop_top");
    const bm_outcome = test_engine.plan(bm_target, facts);
    try std.testing.expectEqualStrings("plan", @tagName(bm_outcome));
    try std.testing.expectEqual(test_pos(0, 75), bm_outcome.plan.target);
}

const test_engine_2 = test_self;
const test_target_mod_2 = seek_target;
const test_scheduler_2 = ra8_chip.core.scheduler;

const test_Pos_2 = test_scheduler_2.Position;

fn test_pos_2(branch: u32, r: u64) test_Pos_2 {
    return .{ .branch = branch, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

fn test_ckpt_2(branch: u32, r: u64, id: u32) test_engine_2.Checkpoint {
    return .{ .position = test_pos_2(
        branch,
        r,
    ), .id = id, .object = [_]u8{
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
        0xAB,
    } };
}

test "a forward seek replays from the live cursor when it is nearest" {
    const facts: test_engine_2.Facts = .{
        .current = test_pos_2(0, 100),
        .checkpoints = &[_]test_engine_2.Checkpoint{test_ckpt_2(0, 90, 1)},
    };
    const outcome = test_engine_2.plan(
        .{ .position = .{ .position = test_pos_2(0, 105), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("current", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u64, 5), outcome.plan.replay_rounds);
}

test "a forward seek replays from the checkpoint when it is nearest" {
    const facts: test_engine_2.Facts = .{
        .current = test_pos_2(0, 100),
        .checkpoints = &[_]test_engine_2.Checkpoint{test_ckpt_2(0, 115, 7)},
    };
    const outcome = test_engine_2.plan(
        .{ .position = .{ .position = test_pos_2(0, 120), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("checkpoint", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u32, 7), outcome.plan.base.checkpoint.id);
    try std.testing.expectEqual(@as(u64, 5), outcome.plan.replay_rounds);
}

test "a forward tie goes to the live cursor" {
    const facts: test_engine_2.Facts = .{
        .current = test_pos_2(0, 100),
        .checkpoints = &[_]test_engine_2.Checkpoint{ test_ckpt_2(0, 90, 1), test_ckpt_2(0, 60, 2) },
    };
    const outcome = test_engine_2.plan(
        .{ .position = .{ .position = test_pos_2(0, 100), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("current", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u64, 0), outcome.plan.replay_rounds);
}

test "a forward seek with no checkpoint starts from the cursor" {
    const facts: test_engine_2.Facts = .{ .current = test_pos_2(0, 40), .checkpoints = &[_]test_engine_2.Checkpoint{} };
    const outcome = test_engine_2.plan(
        .{ .position = .{ .position = test_pos_2(0, 50), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("current", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u64, 10), outcome.plan.replay_rounds);
}

test "a backward seek replays from the nearest checkpoint at or before it" {
    const facts: test_engine_2.Facts = .{
        .current = test_pos_2(0, 100),
        .checkpoints = &[_]test_engine_2.Checkpoint{ test_ckpt_2(0, 64, 3), test_ckpt_2(0, 20, 2) },
    };
    const outcome = test_engine_2.plan(
        .{ .position = .{ .position = test_pos_2(0, 70), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("checkpoint", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u32, 3), outcome.plan.base.checkpoint.id);
    try std.testing.expectEqual(@as(u64, 6), outcome.plan.replay_rounds);
}

test "a backward seek with no checkpoint at or before it is pending, naming the window" {
    const facts: test_engine_2.Facts = .{
        .current = test_pos_2(0, 100),
        .checkpoints = &[_]test_engine_2.Checkpoint{test_ckpt_2(0, 120, 4)},
    };
    const outcome = test_engine_2.plan(
        .{ .position = .{ .position = test_pos_2(0, 70), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("pending", @tagName(outcome));
    try std.testing.expectEqualStrings("the reverse window's undo base", outcome.pending.what);
}

test "another line's seek is pending, never planned across branches" {
    const facts: test_engine_2.Facts = .{
        .current = test_pos_2(0, 100),
        .checkpoints = &[_]test_engine_2.Checkpoint{test_ckpt_2(1, 90, 5)},
    };
    const outcome = test_engine_2.plan(
        .{ .position = .{ .position = test_pos_2(1, 90), .branch_named = true } },
        facts,
    );
    try std.testing.expectEqualStrings("pending", @tagName(outcome));
    try std.testing.expectEqualStrings("another line's seek", outcome.pending.what);
}

test "target kinds whose indexes have not landed come back pending" {
    const facts: test_engine_2.Facts = .{ .current = test_pos_2(
        0,
        100,
    ), .checkpoints = &[_]test_engine_2.Checkpoint{} };
    const cases = [_]struct { target: test_target_mod_2.Target, want: []const u8 }{
        .{ .target = .{ .time = .{ .relative = false, .ns = 1_500 } }, .want = "the virtual-time index" },
        .{ .target = .{ .percent = .{ .relative = false, .basis_points = 2_500 } }, .want = "the virtual-time index" },
        .{ .target = .{ .frame = .{ .index = 4 } }, .want = "the frame index" },
        .{ .target = .{ .frame = .prev }, .want = "the frame index" },
        .{ .target = .{ .iteration = .{ .n = 3 } }, .want = "the round-boundary index" },
        .{ .target = .{ .bookmark = .{ .name = "boot" } }, .want = "bookmark storage" },
        .{ .target = .{ .point = .{ .address = 0x0800_0100, .nth = 2 } }, .want = "the arrival index" },
    };
    for (cases) |case| {
        const outcome = test_engine_2.plan(case.target, facts);
        try std.testing.expectEqualStrings("pending", @tagName(outcome));
        try std.testing.expectEqualStrings(case.want, outcome.pending.what);
    }
}

const test_engine_3 = test_self;
const test_scheduler_3 = ra8_chip.core.scheduler;

const test_Pos_3 = test_scheduler_3.Position;

fn test_pos_3(branch: u32, r: u64) test_Pos_3 {
    return .{ .branch = branch, .r = r, .phase = .cpu0, .o = 0, .gap = .retired };
}

fn test_ckpt_3(branch: u32, r: u64, id: u32) test_engine_3.Checkpoint {
    return .{
        .position = test_pos_3(branch, r),
        .id = id,
        .object = @splat(0x5A),
    };
}

test "forward seek inside window selects window redo base" {
    const facts: test_engine_3.Facts = .{
        .current = test_pos_3(0, 100),
        .checkpoints = &[_]test_engine_3.Checkpoint{test_ckpt_3(0, 50, 1)},
        .window = .{
            .start = test_pos_3(0, 80),
            .end = test_pos_3(0, 150),
            .at = test_pos_3(0, 100),
            .line = 0,
            .slots = 70,
        },
    };
    const outcome = test_engine_3.plan(
        .{ .position = .{ .position = test_pos_3(0, 120), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("window", @tagName(outcome.plan.base));
    try std.testing.expectEqual(test_engine_3.WindowDirection.redo, outcome.plan.base.window.dir);
    try std.testing.expectEqual(@as(u64, 20), outcome.plan.replay_rounds);
    try std.testing.expectEqual(@as(u64, 120), outcome.plan.base.window.position.r);
}

test "backward seek inside window selects window undo base" {
    const facts: test_engine_3.Facts = .{
        .current = test_pos_3(0, 100),
        .checkpoints = &[_]test_engine_3.Checkpoint{test_ckpt_3(0, 50, 1)},
        .window = .{
            .start = test_pos_3(0, 80),
            .end = test_pos_3(0, 150),
            .at = test_pos_3(0, 100),
            .line = 0,
            .slots = 70,
        },
    };
    const outcome = test_engine_3.plan(
        .{ .position = .{ .position = test_pos_3(0, 85), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("window", @tagName(outcome.plan.base));
    try std.testing.expectEqual(test_engine_3.WindowDirection.undo, outcome.plan.base.window.dir);
    try std.testing.expectEqual(@as(u64, 15), outcome.plan.replay_rounds);
    try std.testing.expectEqual(@as(u64, 85), outcome.plan.base.window.position.r);
}

test "backward seek inside window with no checkpoints succeeds via window" {
    const facts: test_engine_3.Facts = .{
        .current = test_pos_3(0, 100),
        .checkpoints = &.{},
        .window = .{
            .start = test_pos_3(0, 80),
            .end = test_pos_3(0, 100),
            .at = test_pos_3(0, 100),
            .line = 0,
            .slots = 20,
        },
    };
    const outcome = test_engine_3.plan(
        .{ .position = .{ .position = test_pos_3(0, 90), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("window", @tagName(outcome.plan.base));
    try std.testing.expectEqual(test_engine_3.WindowDirection.undo, outcome.plan.base.window.dir);
    try std.testing.expectEqual(@as(u64, 10), outcome.plan.replay_rounds);
}

test "seek outside window boundaries falls back to checkpoint or pending" {
    const facts: test_engine_3.Facts = .{
        .current = test_pos_3(0, 100),
        .checkpoints = &[_]test_engine_3.Checkpoint{test_ckpt_3(0, 50, 1)},
        .window = .{
            .start = test_pos_3(0, 80),
            .end = test_pos_3(0, 100),
            .at = test_pos_3(0, 100),
            .line = 0,
            .slots = 20,
        },
    };
    // Target r=70 is before window start r=80: uses checkpoint
    const outcome = test_engine_3.plan(
        .{ .position = .{ .position = test_pos_3(0, 70), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("checkpoint", @tagName(outcome.plan.base));
    try std.testing.expectEqual(@as(u32, 1), outcome.plan.base.checkpoint.id);
    try std.testing.expectEqual(@as(u64, 20), outcome.plan.replay_rounds);

    // Target r=40 is before any checkpoint: pending
    const outcome_pending = test_engine_3.plan(
        .{ .position = .{ .position = test_pos_3(0, 40), .branch_named = false } },
        facts,
    );
    try std.testing.expectEqualStrings("pending", @tagName(outcome_pending));
    try std.testing.expectEqualStrings("the reverse window's undo base", outcome_pending.pending.what);
}

test "backBase chooses window undo when cursor is covered and not at start" {
    const facts: test_engine_3.Facts = .{
        .current = test_pos_3(0, 100),
        .checkpoints = &[_]test_engine_3.Checkpoint{test_ckpt_3(0, 50, 1)},
        .window = .{
            .start = test_pos_3(0, 80),
            .end = test_pos_3(0, 100),
            .at = test_pos_3(0, 100),
            .line = 0,
            .slots = 20,
        },
    };
    const outcome = test_engine_3.backBase(test_pos_3(0, 100), facts);
    try std.testing.expectEqualStrings("plan", @tagName(outcome));
    try std.testing.expectEqualStrings("window", @tagName(outcome.plan.base));
    try std.testing.expectEqual(test_engine_3.WindowDirection.undo, outcome.plan.base.window.dir);

    // When cursor is at window start (r=80), window cannot undo: falls back to checkpoint
    const outcome_at_start = test_engine_3.backBase(test_pos_3(0, 80), facts);
    try std.testing.expectEqualStrings("plan", @tagName(outcome_at_start));
    try std.testing.expectEqualStrings("checkpoint", @tagName(outcome_at_start.plan.base));
}
