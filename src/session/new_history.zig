//! A different image starts a new history (time-travel design section 11).
//!
//! The old history's lines describe another program's run, so loading a
//! different image never forks from them and is never refused: the session
//! drops its lines back to a fresh base line, asks the application to open
//! a new history if it bound a hook for that, and loads the image live. A
//! session that records into a persistent history but has no such hook
//! stops recording rather than mixing two programs into one history.
const std = @import("std");

const api = @import("api.zig");
const apply = @import("apply.zig");
const async_traffic = @import("history/async_traffic.zig");
const branch_mod = @import("history/branch.zig");
const chip = @import("ra8_chip");
const fork_router = @import("history/fork_router.zig");
const history_root = @import("history/root.zig");
const line = @import("line.zig");
const replay_feeder = @import("history/replay_feeder.zig");
const stop_machine = @import("stop_machine.zig");
const write_undo = @import("write_undo.zig");

const Session = api.Session;
const Core = api.Core;

/// Whether `image` is a different program from the one this session's
/// history recorded for `core`. A session with no history has nothing to
/// differ from.
pub fn differs(self: *const Session, core: Core, image: []const u8) bool {
    const id = history_root.identity(image);
    if (self.root) |root| {
        const expected = switch (core) {
            .cpu0 => root.elf0.identity,
            .cpu1 => if (root.elf1) |elf1| elf1.identity else return true,
        };
        return !std.mem.eql(u8, &expected, &id);
    }
    if (self.fork_router == null) return false;
    const seen = self.image_identity[@backingInt(core)] orelse return false;
    return !std.mem.eql(u8, &seen, &id);
}

/// Starts a new history for `image` on `core` and loads it live. The
/// fresh graph is made and the image loaded before anything else changes,
/// so running out of memory or a load that fails leaves the old image's
/// lines, identity and history as they were.
pub fn start(self: *Session, core: Core, image: []const u8) anyerror!void {
    var fresh: ?branch_mod.BranchGraph = null;
    if (self.fork_router) |router| if (router.graph) |graph| {
        fresh = try branch_mod.BranchGraph.init(graph.allocator);
    };
    errdefer if (fresh) |*graph| graph.deinit();
    if (self.persistent_recorder) |rec| try rec.force();
    try apply.applyAction(self, .{ .load = .{ .core = core, .image = image } });
    defer write_undo.loaded(self);
    resetLines(self, &fresh);
    self.root = null;
    self.image_identity = .{ null, null };
    self.image_identity[@backingInt(core)] = history_root.identity(image);
    const hook = self.new_history orelse return stopRecording(self);
    hook.startFn(hook.context, core, image) catch |err| {
        stopRecording(self);
        return err;
    };
    if (self.root == null) stopRecording(self);
}

/// Ends recording into the old history without touching it: the recorder
/// stages, checkpoints and commits nothing more (its checkpoint policy
/// shares it), and branches.bin is never rewritten for the new program.
fn stopRecording(self: *Session) void {
    if (self.persistent_recorder) |rec| rec.stopped = true;
    self.persistent_recorder = null;
    if (self.history) |h| h.recorder = null;
    self.graph_sink = null;
}

/// Back to a single base line: no branches, no pending fork, nothing
/// queued or replayed. `fresh` is the graph swapped in; it is spent here.
fn resetLines(self: *Session, fresh: *?branch_mod.BranchGraph) void {
    _ = async_traffic.clearOnFork(self);
    replay_feeder.release(self);
    line.setReplaying(self, false);
    self.replay_failure = null;
    const router = self.fork_router orelse return;
    router.cancel();
    router.first_fork_confirmed = false;
    router.seq = 0;
    if (router.graph) |graph| {
        graph.deinit();
        graph.* = fresh.*.?;
        fresh.* = null;
    }
    router.switchActiveLine(branch_mod.root_branch_id);
    line.stampLine(self);
}

const LoaderStub = struct {
    fail: bool = false,
    loads: usize = 0,

    fn load(ctx: *anyopaque, _: Core, _: []const u8) anyerror!void {
        const self: *LoaderStub = @ptrCast(@alignCast(ctx));
        self.loads += 1;
        if (self.fail) return error.LoadFailed;
    }
};

const HookStub = struct {
    fail: bool = false,
    calls: usize = 0,

    fn onNew(ctx: *anyopaque, _: Core, _: []const u8) anyerror!void {
        const self: *HookStub = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.fail) return error.HookFailed;
    }
};

test "new_history differs checks root elf identities and router image_identity" {
    var machine: stop_machine.Machine = .{};
    var session: Session = .{ .live = .{ .core = undefined, .machine = &machine, .budget = 0 } };
    try std.testing.expect(!differs(&session, .cpu0, "prog-a"));

    const root: history_root.Root = .{
        .snapshot_version = 1,
        .elf0 = .{ .identity = history_root.identity("prog-a"), .bytes = &.{} },
    };
    session.root = &root;
    try std.testing.expect(!differs(&session, .cpu0, "prog-a"));
    try std.testing.expect(differs(&session, .cpu0, "prog-b"));
    try std.testing.expect(differs(&session, .cpu1, "prog-a"));

    session.root = null;
    var router = fork_router.ForkRouter.init(std.testing.allocator, null);
    defer router.deinit();
    session.fork_router = &router;
    session.image_identity[0] = history_root.identity("prog-a");
    try std.testing.expect(!differs(&session, .cpu0, "prog-a"));
    try std.testing.expect(differs(&session, .cpu0, "prog-b"));
    try std.testing.expect(!differs(&session, .cpu1, "prog-b"));
}

test "new_history start rolls back on load failure and resets lines and replay state on success" {
    var graph = try branch_mod.BranchGraph.init(std.testing.allocator);
    defer graph.deinit();
    const child = try graph.addBranch(
        branch_mod.root_branch_id,
        .{ .branch = branch_mod.root_branch_id, .r = 5, .phase = .cpu0, .o = 0, .gap = .retired },
        .writes,
        10,
    );
    var router = fork_router.ForkRouter.init(std.testing.allocator, &graph);
    defer router.deinit();
    router.switchActiveLine(child);
    var grid: chip.core.scheduler.State = .{ .at = .{ .branch = child, .r = 5, .phase = .cpu0, .o = 0, .gap = .retired } };
    var machine: stop_machine.Machine = .{};
    var loader: LoaderStub = .{ .fail = true };
    var hook: HookStub = .{ .fail = true };
    var session: Session = .{
        .live = .{ .core = undefined, .machine = &machine, .budget = 0 },
        .grid = &grid,
        .fork_router = &router,
        .loader = .{ .context = @ptrCast(&loader), .loadFn = LoaderStub.load },
        .new_history = .{ .context = @ptrCast(&hook), .startFn = HookStub.onNew },
        .replaying = true,
        .replay_failure = .{ .source = .camera, .err = error.OldFault },
    };
    session.image_identity[0] = history_root.identity("old-prog");

    // Failed load must preserve branch graph, active line, and identity with 0 leaks.
    try std.testing.expectError(error.LoadFailed, start(&session, .cpu0, "new-prog"));
    try std.testing.expectEqual(child, router.active_line);
    try std.testing.expectEqual(@as(usize, 2), graph.nodes.count());
    try std.testing.expect(session.replaying);

    // Succeeding load resets graph to root, clears replay state, and propagates hook failure.
    loader.fail = false;
    try std.testing.expectError(error.HookFailed, start(&session, .cpu0, "new-prog"));
    try std.testing.expectEqual(branch_mod.root_branch_id, router.active_line);
    try std.testing.expectEqual(branch_mod.root_branch_id, grid.at.branch);
    try std.testing.expectEqual(@as(usize, 1), graph.nodes.count());
    try std.testing.expect(!session.replaying);
    try std.testing.expect(session.replay_failure == null);
    try std.testing.expect(!differs(&session, .cpu0, "new-prog"));
}
