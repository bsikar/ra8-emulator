//! Pure session-layer recovery decision over candidate branches.bin buffers.
//!
//! A temporary file that decodes cleanly represents the newest completed commit
//! (written and synced before the atomic rename was attempted), so it is preferred
//! over the current file regardless of branch counts. If the temporary file is
//! missing or invalid, the current file is adopted if valid. If neither decodes,
//! recovery yields a graph rebuilt from log branch records or the base line.
const std = @import("std");

const branch_mod = @import("branch.zig");
const codec = @import("branches_codec.zig");
const history_format = @import("format.zig");
const ra8_chip = @import("ra8_chip");
const test_record = @import("record.zig");

pub const Action = enum {
    use_temp,
    use_current,
    use_base,
};

const RecoveryResult = struct {
    graph: branch_mod.BranchGraph,
    action: Action,
};

/// Pure recovery decision selecting between current bytes, temp bytes, and log frames.
pub fn recover(
    allocator: std.mem.Allocator,
    current_bytes: ?[]const u8,
    temp_bytes: ?[]const u8,
    log_frames: ?[]const history_format.Frame,
) !RecoveryResult {
    // 1. A temporary file that decodes cleanly is the newest completed commit.
    if (temp_bytes) |tb| {
        if (codec.decode(allocator, tb)) |graph| {
            return RecoveryResult{
                .graph = graph,
                .action = .use_temp,
            };
        } else |err| {
            if (err == error.OutOfMemory) return err;
            std.log.warn("branches_recover: ignoring invalid temp graph: {s}", .{@errorName(err)});
        }
    }

    // 2. Temp was absent or invalid. Adopt current file if it decodes cleanly.
    if (current_bytes) |cb| {
        if (codec.decode(allocator, cb)) |graph| {
            return RecoveryResult{
                .graph = graph,
                .action = .use_current,
            };
        } else |err| {
            if (err == error.OutOfMemory) return err;
            std.log.warn("branches_recover: ignoring invalid current graph: {s}", .{@errorName(err)});
        }
    }

    // 3. Neither decodes. Fall back to event log reconstruction if frames are provided.
    if (log_frames) |frames| {
        if (frames.len > 0) {
            const graph = try codec.rebuildFromLogFrames(allocator, frames);
            return RecoveryResult{
                .graph = graph,
                .action = .use_base,
            };
        }
    }

    // 4. Default to base line only.
    const base_graph = try branch_mod.BranchGraph.init(allocator);
    return RecoveryResult{
        .graph = base_graph,
        .action = .use_base,
    };
}

const replay_mod = @import("replay.zig");

/// Raises each branch's recorded end to the newest record its own segment
/// holds. branches.bin is rewritten on structural changes only, so the
/// ends it carries can trail the log; the log's canonical positions are
/// where the ends are recovered from.
fn raiseEnds(graph: *branch_mod.BranchGraph, log_bytes: []const u8) !void {
    _ = try replay_mod.replay(log_bytes, graph, raiseOne);
}

fn raiseOne(graph: *branch_mod.BranchGraph, entry: replay_mod.Entry) anyerror!void {
    const at = switch (entry) {
        .root => return,
        inline else => |hit| hit.header.position,
    };
    const node = graph.nodes.getPtr(at.branch) orelse return;
    if (branch_mod.scalarOrder(at, node.recorded_end) == .gt) node.recorded_end = at;
}

/// The frames of a committed log stream, decoded up to its torn tail; the
/// payloads borrow `log_bytes`.
fn framesOf(allocator: std.mem.Allocator, log_bytes: []const u8) ![]history_format.Frame {
    var frames: std.ArrayList(history_format.Frame) = .empty;
    errdefer frames.deinit(allocator);
    var at: usize = 0;
    while (at < log_bytes.len) {
        const hit = history_format.decode(log_bytes[at..]) catch |err| switch (err) {
            error.Truncated => break,
            else => return err,
        };
        try frames.append(allocator, hit.frame);
        at += hit.consumed;
    }
    return frames.toOwnedSlice(allocator);
}

/// Recovery over branches.bin's two candidates with the log as the last
/// source: a graph rebuilt from the log's Branch records when neither file
/// decodes, and every branch's recorded end raised from the log.
pub fn recoverWithLog(
    allocator: std.mem.Allocator,
    current_bytes: ?[]const u8,
    temp_bytes: ?[]const u8,
    log_bytes: []const u8,
) !RecoveryResult {
    const frames = try framesOf(allocator, log_bytes);
    defer allocator.free(frames);
    var result = try recover(allocator, current_bytes, temp_bytes, frames);
    errdefer result.graph.deinit();
    try raiseEnds(&result.graph, log_bytes);
    return result;
}

const test_self = @This();

const recover_mod = test_self;
const test_record_2 = test_record;
const test_format = history_format;
const scheduler = ra8_chip.core.scheduler;

const Position = scheduler.Position;
const test_BranchGraph = branch_mod.BranchGraph;

fn makePos(branch: u32, r: u64, o: u32) Position {
    return .{
        .branch = branch,
        .r = r,
        .phase = .cpu0,
        .o = o,
        .gap = .retired,
    };
}

test "valid temp + valid file where temp has FEWER branches (temp wins)" {
    const gpa = std.testing.allocator;

    // Current file has 3 branches (0, 1, 2)
    var current_graph = try test_BranchGraph.init(gpa);
    defer current_graph.deinit();
    const b1 = try current_graph.addBranch(0, makePos(0, 30, 0), .writes, 100);
    _ = try current_graph.addBranch(b1, makePos(b1, 60, 0), .taps, 200);
    const current_bytes = try codec.encodeAlloc(&current_graph, gpa);
    defer gpa.free(current_bytes);

    // Temp file has only 1 branch (0), representing a deletion committed to temp
    var temp_graph = try test_BranchGraph.init(gpa);
    defer temp_graph.deinit();
    const temp_bytes = try codec.encodeAlloc(&temp_graph, gpa);
    defer gpa.free(temp_bytes);

    // Temp is the newest completed commit before rename: temp MUST win!
    var res = try recover_mod.recover(gpa, current_bytes, temp_bytes, null);
    defer res.graph.deinit();

    try std.testing.expectEqual(recover_mod.Action.use_temp, res.action);
    try std.testing.expectEqual(@as(usize, 1), res.graph.nodes.count());
    try std.testing.expect(res.graph.get(0) != null);
    try std.testing.expect(res.graph.get(b1) == null);
}

test "torn temp + valid file (file wins)" {
    const gpa = std.testing.allocator;

    var current_graph = try test_BranchGraph.init(gpa);
    defer current_graph.deinit();
    const b1 = try current_graph.addBranch(0, makePos(0, 30, 0), .writes, 100);
    const current_bytes = try codec.encodeAlloc(&current_graph, gpa);
    defer gpa.free(current_bytes);

    // Torn/corrupt temp
    const torn_temp = current_bytes[0 .. current_bytes.len / 2];

    var res = try recover_mod.recover(gpa, current_bytes, torn_temp, null);
    defer res.graph.deinit();

    try std.testing.expectEqual(recover_mod.Action.use_current, res.action);
    try std.testing.expectEqual(@as(usize, 2), res.graph.nodes.count());
    try std.testing.expect(res.graph.get(b1) != null);
}

test "both invalid (base line)" {
    const gpa = std.testing.allocator;

    const garbage_current = "garbage file data";
    const garbage_temp = "garbage temp data";

    var res = try recover_mod.recover(gpa, garbage_current, garbage_temp, null);
    defer res.graph.deinit();

    try std.testing.expectEqual(recover_mod.Action.use_base, res.action);
    try std.testing.expectEqual(@as(usize, 1), res.graph.nodes.count());
    try std.testing.expect(res.graph.get(0) != null);
}

test "missing both (base line)" {
    const gpa = std.testing.allocator;

    var res = try recover_mod.recover(gpa, null, null, null);
    defer res.graph.deinit();

    try std.testing.expectEqual(recover_mod.Action.use_base, res.action);
    try std.testing.expectEqual(@as(usize, 1), res.graph.nodes.count());
    try std.testing.expect(res.graph.get(0) != null);
}

test "missing both with log frames (log rebuild)" {
    const gpa = std.testing.allocator;

    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try test_record_2.encodeBranch(&buf.writer, .{ .position = makePos(0, 45, 0), .seq = 1 }, .{
        .id = 1,
        .parent = 0,
        .fork_at = makePos(0, 45, 0),
        .reason = .plug_unplug_fault,
    });
    const f_bytes = try gpa.dupe(u8, buf.written());
    defer gpa.free(f_bytes);

    const frames = [_]test_format.Frame{
        .{ .kind = @backingInt(test_record_2.Kind.branch), .payload = f_bytes },
    };

    var res = try recover_mod.recover(gpa, null, null, &frames);
    defer res.graph.deinit();

    try std.testing.expectEqual(recover_mod.Action.use_base, res.action);
    try std.testing.expectEqual(@as(usize, 2), res.graph.nodes.count());
    const b1 = res.graph.get(1).?;
    try std.testing.expectEqual(test_record_2.ForkReason.plug_unplug_fault, b1.reason);
}

fn test_frame(gpa: std.mem.Allocator, out: *std.Io.Writer, kind: test_record_2.Kind, encode: anytype) !void {
    var payload: std.Io.Writer.Allocating = .init(gpa);
    defer payload.deinit();
    try encode(&payload.writer);
    try test_format.encode(out, @backingInt(kind), payload.written());
}

test "recovery with the log rebuilds the lines and raises each recorded end from it" {
    const gpa = std.testing.allocator;
    var log: std.Io.Writer.Allocating = .init(gpa);
    defer log.deinit();
    const Enc = struct {
        fn branch(w: *std.Io.Writer) !void {
            try test_record_2.encodeBranch(w, .{ .position = makePos(1, 45, 0), .seq = 1 }, .{
                .id = 1,
                .parent = 0,
                .fork_at = makePos(1, 45, 0),
                .reason = .writes,
            });
        }
        fn child(w: *std.Io.Writer) !void {
            try test_record_2.encodeIntervention(
                w,
                .{ .position = makePos(1, 70, 3), .seq = 2 },
                .{ .what = .keystroke, .body = "k" },
            );
        }
        fn root(w: *std.Io.Writer) !void {
            try test_record_2.encodeIntervention(
                w,
                .{ .position = makePos(0, 30, 0), .seq = 3 },
                .{ .what = .keystroke, .body = "k" },
            );
        }
    };
    try test_frame(gpa, &log.writer, .branch, Enc.branch);
    try test_frame(gpa, &log.writer, .intervention, Enc.child);
    try test_frame(gpa, &log.writer, .intervention, Enc.root);

    // No branches.bin at all: the log's own records are the graph, and the
    // ends branches.bin would have carried come from the newest record each
    // line's segment holds.
    var res = try recover_mod.recoverWithLog(gpa, null, null, log.written());
    defer res.graph.deinit();
    try std.testing.expectEqual(@as(usize, 2), res.graph.nodes.count());
    try std.testing.expectEqual(@as(u64, 70), res.graph.get(1).?.recorded_end.r);
    try std.testing.expectEqual(@as(u32, 3), res.graph.get(1).?.recorded_end.o);
    try std.testing.expectEqual(@as(u64, 30), res.graph.get(0).?.recorded_end.r);

    // A stale branches.bin keeps its lines and is raised the same way.
    var stale = try test_BranchGraph.init(gpa);
    defer stale.deinit();
    _ = try stale.addBranch(0, makePos(0, 45, 0), .writes, 0);
    const bytes = try codec.encodeAlloc(&stale, gpa);
    defer gpa.free(bytes);
    var raised = try recover_mod.recoverWithLog(gpa, bytes, null, log.written());
    defer raised.graph.deinit();
    try std.testing.expectEqual(recover_mod.Action.use_current, raised.action);
    try std.testing.expectEqual(@as(u64, 70), raised.graph.get(1).?.recorded_end.r);
}
