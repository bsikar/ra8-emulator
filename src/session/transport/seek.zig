//! The transport's seek machinery: planning from the committed log's
//! facts, restore-and-replay execution, rate sampling and ETA estimation.
//!
//! A seek's target text is parsed at the door. With no history bridge
//! bound a seek stays NotReady; with one bound the transport plans it
//! from the committed log's facts and executes it: restore the chosen
//! base's checkpoint object, then run forward until the landing
//! position, reached in the position's own order (round, then phase,
//! offset, gap), never before it within the target's round.

const std = @import("std");

const api = @import("../api.zig");
const command_mod = @import("command.zig");
const run_slice = @import("../run_slice.zig");
const seek_engine = @import("../history/seek_engine.zig");
const seek_target = @import("../history/seek_target.zig");
const transport_mod = @import("transport.zig");

const Transport = transport_mod.Transport;
const Job = transport_mod.Job;
const Error = command_mod.Error;
const Ticket = command_mod.Ticket;

/// The wall span a seek's ETA rate window covers before it slides.
const rate_window_ns: u64 = 5 * std.time.ns_per_s;

/// The two moments a seek's ETA divides by: the window's opening
/// sample and the newest one. The opening sample slides forward
/// whenever the span would outgrow the contract's five seconds, so
/// the rate stays a recent one.
const RateWindow = struct {
    window_wall_ns: u64 = 0,
    window_r: u64 = 0,
    last_wall_ns: u64 = 0,
    last_r: u64 = 0,
    has: bool = false,
};

/// A seek job's resolved plan: where it lands and where its replay
/// starts.
pub const SeekKind = struct {
    /// The seek's landing position, phase included.
    target: seek_engine.Position,
    /// Where the replay starts.
    base: seek_engine.Base,
    /// Whether a checkpoint base's object is already restored.
    restored: bool = false,
    /// Wall moments and replay rounds the job's ETA rate comes from.
    rate: RateWindow = .{},
};

/// What the application hears of the transport: every command as it
/// arrives (the epoch a background reader must drop its work at), and
/// every seek as it is planned, with the facts it planned from (valid for
/// the call only), which is where a prefetcher learns the cursor's heading.
pub const Hook = struct {
    context: *anyopaque,
    commandFn: *const fn (context: *anyopaque) void,
    plannedFn: *const fn (context: *anyopaque, plan: seek_engine.Plan, facts: seek_engine.Facts) void,
    /// Optional predicate: when returning true for a planned seek, the
    /// transport preserves the warm prefetch epoch instead of canceling it.
    warmSeekFn: ?*const fn (context: *anyopaque, plan: seek_engine.Plan, facts: seek_engine.Facts) bool = null,
};

/// Validate, plan and queue a seek against the bound history bridge.
pub fn queue(self: *Transport, text: []const u8) !Ticket {
    var target = seek_target.parse(text) catch return Error.InvalidArgs;
    const bridge = self.history orelse return Error.NotReady;
    const facts = try gatherSeekFacts(self, bridge);
    applyBranchDefault(self, &target);
    const planned = switch (seek_engine.plan(target, facts)) {
        .plan => |p| p,
        .pending => return Error.NotReady,
    };
    if (self.session.grid == null) return Error.InvalidArgs;
    const core = self.session.currentCore();
    const prior = transport_mod.budgetOf(self.session, core);
    if (!shouldKeepWarm(self.hook, planned, facts)) {
        if (self.hook) |hook| hook.commandFn(hook.context);
    }
    self.cancel();
    self.epoch += 1;
    const ticket = self.issue();
    self.job = .{
        .ticket = ticket,
        .epoch = self.epoch,
        .core = core,
        .kind = .{ .seek = .{ .target = planned.target, .base = planned.base } },
        .prior_budget = prior,
    };
    if (self.hook) |hook| hook.plannedFn(hook.context, planned, facts);
    return ticket;
}

fn gatherSeekFacts(self: *Transport, bridge: transport_mod.Bridge) Error!seek_engine.Facts {
    var facts = bridge.facts(bridge.context) catch return Error.HistoryBroken;
    if (self.session.fork_router) |router| {
        facts.graph = router.graph;
        facts.active_line = router.active_line;
    }
    if (self.session.nav_index) |nav| facts.nav = nav;
    if (self.session.window) |w| {
        if (w.ready() and w.start() != null and w.end() != null and w.at() != null) {
            facts.window = .{
                .start = w.start().?,
                .end = w.end().?,
                .at = w.at().?,
                .line = w.line,
                .slots = w.count(),
            };
        }
    }
    return facts;
}

fn applyBranchDefault(self: *Transport, target: *seek_target.Target) void {
    if (target.* == .position and !target.position.branch_named) {
        target.position.position.branch = self.session.currentPosition().branch;
        target.position.branch_named = true;
    }
}

fn shouldKeepWarm(hook_opt: ?Hook, planned: seek_engine.Plan, facts: seek_engine.Facts) bool {
    const hook = hook_opt orelse return false;
    const check = hook.warmSeekFn orelse return false;
    return check(hook.context, planned, facts);
}

fn tryWalkWindowToCheckpoint(self: *Transport, pos: seek_engine.Position) bool {
    if (self.session.grid == null) return false;
    const w = self.session.window orelse return false;
    if (!w.ready() or w.count() == 0 or !w.covers(pos)) return false;
    return w.walkToPosition(pos) catch false;
}

/// Restores a checkpoint base through the bound history bridge and replants
/// the reverse window at the restored machine state.
pub fn restoreCheckpointBase(
    self: *Transport,
    bridge: transport_mod.Bridge,
    checkpoint: @FieldType(seek_engine.Base, "checkpoint"),
) !void {
    var name: [32]u8 = undefined;
    transport_mod.objectName(checkpoint.object, &name);
    try bridge.restore(bridge.context, &name);
    self.session.stampLine();
    self.session.replantWindow();
    if (bridge.logBytes) |read| try self.session.loadReplayInterventions(try read(bridge.context));
}

fn seekWindowBase(self: *Transport, seek_job: *SeekKind, win: anytype) !?api.Ended {
    const w = self.session.window orelse return Error.NotReady;
    const grid = self.session.grid orelse return error.NoGrid;
    const ord = self.session.comparePositions(grid.at, seek_job.target) catch return error.OtherLine;
    if (ord == .eq) return transport_mod.reached();
    if (win.dir == .undo or ord == .gt) return seekWindowUndo(self, w, seek_job);
    return seekWindowRedo(self, w, seek_job);
}

fn flushSideWarn(w: anytype, had_complex: bool) void {
    w.flushSide(had_complex) catch |err| {
        std.log.warn("seek: flushSide on error path failed: {s}", .{@errorName(err)});
    };
}

fn seekWindowUndo(self: *Transport, w: anytype, seek_job: *SeekKind) !?api.Ended {
    var moved = false;
    var had_complex = false;
    errdefer if (moved) flushSideWarn(w, had_complex);
    while (w.cursor() > 0) {
        const at = w.at() orelse return error.NoGrid;
        const cmp = self.session.comparePositions(at, seek_job.target) catch return error.OtherLine;
        if (cmp != .gt) break;
        if (w.slotAt(w.cursor() - 1).kind == .complex) had_complex = true;
        if (!try w.undoStep()) break;
        moved = true;
    }
    if (moved) try w.flushSide(had_complex);
    const final_at = self.session.grid orelse return error.NoGrid;
    const final_cmp = self.session.comparePositions(final_at.at, seek_job.target) catch return error.OtherLine;
    if (final_cmp == .eq) return transport_mod.reached();
    return fallbackSeekToCheckpoint(self, seek_job);
}

fn fallbackSeekToCheckpoint(self: *Transport, seek_job: *SeekKind) !?api.Ended {
    const bridge = self.history orelse return error.TargetBeforeHistory;
    var facts = bridge.facts(bridge.context) catch return error.TargetBeforeHistory;
    if (self.session.fork_router) |router| {
        facts.graph = router.graph;
        facts.active_line = router.active_line;
    }
    var earlier: ?seek_engine.Checkpoint = null;
    for (facts.checkpoints) |c| {
        const before = self.session.comparePositions(c.position, seek_job.target) catch continue;
        if (before == .gt) continue;
        if (earlier == null or c.position.r > earlier.?.position.r) earlier = c;
    }
    const c = earlier orelse return error.TargetBeforeHistory;
    seek_job.base = .{ .checkpoint = .{ .id = c.id, .object = c.object, .position = c.position } };
    seek_job.restored = false;
    return null;
}

fn seekWindowRedo(self: *Transport, w: anytype, seek_job: *SeekKind) !?api.Ended {
    var moved = false;
    var had_complex = false;
    errdefer if (moved) flushSideWarn(w, had_complex);
    while (w.cursor() < w.count()) {
        const at = w.at() orelse return error.NoGrid;
        const cmp = self.session.comparePositions(at, seek_job.target) catch return error.OtherLine;
        if (cmp != .lt) break;
        if (!try stepWindowRedoSlot(w, &moved, &had_complex)) break;
    }
    if (moved) try w.flushSide(had_complex);
    const final_at = self.session.grid orelse return error.NoGrid;
    const final_cmp = self.session.comparePositions(final_at.at, seek_job.target) catch return error.OtherLine;
    return if (final_cmp == .eq) transport_mod.reached() else null;
}

fn stepWindowRedoSlot(w: anytype, moved: *bool, had_complex: *bool) !bool {
    if (w.slotAt(w.cursor()).kind == .complex) {
        if (moved.*) {
            try w.flushSide(had_complex.*);
            moved.* = false;
            had_complex.* = false;
        }
        _ = try w.redo();
        return true;
    }
    if (!try w.redoStep()) return false;
    moved.* = true;
    return true;
}

fn restoreSeekCheckpoint(
    self: *Transport,
    seek_job: *SeekKind,
    checkpoint: @FieldType(seek_engine.Base, "checkpoint"),
) !void {
    if (tryWalkWindowToCheckpoint(self, checkpoint.position)) {
        if (self.history) |bridge| {
            if (bridge.logBytes) |read| try self.session.loadReplayInterventions(try read(bridge.context));
        }
    } else {
        try self.restoreBase(seek_job.base);
    }
    seek_job.restored = true;
    if (otherLine(self, seek_job.target)) {
        try self.session.switchLine(seek_job.target.branch);
        const bridge = self.history orelse return Error.NotReady;
        if (bridge.logBytes) |read| try self.session.loadReplayInterventions(try read(bridge.context));
    }
}

/// Drive one seek slice: restore a checkpoint base once, then run
/// forward until the landing position. The landing is phase-precise:
/// the first check whose position has reached the target's, in the
/// position's own order, ends the seek there; a check earlier in the
/// target's round keeps running. A stop the run meets on the way
/// settles the seek with it, the way a play's does.
pub fn slice(self: *Transport, job: *Job) !?api.Ended {
    const seek_job = &job.kind.seek;
    switch (seek_job.base) {
        .current => {},
        .checkpoint => |checkpoint| if (!seek_job.restored) {
            try restoreSeekCheckpoint(self, seek_job, checkpoint);
            return null;
        },
        .window => |win| {
            if (try seekWindowBase(self, seek_job, win)) |ended| return ended;
            if (seek_job.base != .window) return null;
        },
    }
    const grid = self.session.grid orelse return error.NoGrid;
    const ord = self.session.comparePositions(grid.at, seek_job.target) catch return error.OtherLine;
    if (ord != .lt) return transport_mod.reached();
    self.session.setReplaying(true);
    defer self.session.setReplaying(false);
    const ended = try landing(self, job, grid.at, seek_job.target);
    if (ended != .count) return ended;
    return null;
}

/// One forward run toward the landing. A target in the round and phase the
/// machine stands in is reached by instruction count, so a position inside a
/// round is landed on and not run past: a target after its poll takes the
/// last instruction as a step, which polls and then runs onto it. The run is
/// reported as spent so the caller's position check settles the seek.
fn landing(self: *Transport, job: *Job, at: seek_engine.Position, target: seek_engine.Position) !api.Ended {
    const session = self.session;
    if (at.r < target.r) return throughRound(self, job);
    if (at.r != target.r) return session.run(job.core, .cont);
    if (at.phase != target.phase) return run_slice.stepReplaySlot(session);
    if (target.o <= at.o) return run_slice.stepReplaySlot(session);
    const phase_core: api.Core = if (target.phase == .cpu1) .cpu1 else .cpu0;
    const dist = target.o - at.o;
    if (target.gap == .polled and dist == 1) {
        const stepped = try session.run(phase_core, .step);
        const spent: api.Ended = .count;
        return if (stepped == .stop and stepped.stop == .stepped) spent else stepped;
    }
    if (target.phase == .cpu1) return run_slice.stepReplaySlot(session);
    const prior = transport_mod.budgetOf(session, phase_core);
    const budget: u64 = if (target.gap == .polled) dist - 1 else dist;
    try session.setRunBudget(phase_core, budget);
    defer session.setRunBudget(phase_core, prior) catch |err| {
        std.log.warn("seek: failed to restore run budget: {s}", .{@errorName(err)});
    };
    return session.run(phase_core, .cont);
}

/// A run toward a later round that halts as that round opens, so a target
/// inside it is then approached by instruction count and never run past. The
/// round observer fires as each round closes and halts the run at the first
/// one that has reached the target's round.
fn throughRound(self: *Transport, job: *Job) !api.Ended {
    const session = self.session;
    if (session.live.checkpoints) |cp| cp.stop = .{ .context = self, .roundFn = &haltAtTargetRound };
    const ended = try session.run(job.core, .cont);
    const halted = ended == .stop and ended.stop == .halt_requested;
    const spent: api.Ended = .count;
    return if (halted) spent else ended;
}

/// Halts the run once a closed round reaches the seek's target round.
fn haltAtTargetRound(context: *anyopaque, at: seek_engine.Position) void {
    const self: *Transport = @ptrCast(@alignCast(context));
    const job = self.job orelse return disarm(self);
    if (job.kind != .seek or at.r < job.kind.seek.target.r) return;
    disarm(self);
    self.session.live.machine.requestHalt();
}

/// Removes the round stop a seek armed.
pub fn disarm(self: *Transport) void {
    if (self.session.live.checkpoints) |cp| cp.stop = null;
}

/// Whether `target` lies off the session's active line.
fn otherLine(self: *const Transport, target: seek_engine.Position) bool {
    const router = self.session.fork_router orelse return false;
    const graph = router.graph orelse return false;
    _ = graph.canonicalize(router.active_line, target) catch return true;
    return false;
}

/// Fold one seek slice into the job's rate window: the slice's
/// opening wall moment paired with the round the slice ended on.
/// The window slides when it outgrows five seconds.
pub fn sampleRate(self: *const Transport, job: *Job, wall_ns: u64) void {
    const grid = self.session.grid orelse return;
    const s = &job.kind.seek.rate;
    const at_r = grid.at.r;
    if (!s.has) {
        s.* = .{ .window_wall_ns = wall_ns, .window_r = at_r, .last_wall_ns = wall_ns, .last_r = at_r, .has = true };
        return;
    }
    s.last_wall_ns = wall_ns;
    s.last_r = at_r;
    if (wall_ns - s.window_wall_ns > rate_window_ns) {
        s.window_wall_ns = wall_ns;
        s.window_r = at_r;
    }
}

/// A seek's arrival estimate: the rounds still to replay divided by
/// the replay rate the job's wall window measured. Null until the
/// window holds both a span and a round of movement, so a seek's
/// first reports and an instant restore-only replay carry none.
pub fn eta(self: *const Transport, job: *const Job) ?u64 {
    const s = &job.kind.seek.rate;
    if (!s.has) return null;
    const wall = s.last_wall_ns -| s.window_wall_ns;
    const rounds = s.last_r -| s.window_r;
    if (wall == 0 or rounds == 0) return null;
    const grid = self.session.grid orelse return null;
    const remaining = job.kind.seek.target.r -| grid.at.r;
    const eta_val = @as(u128, remaining) * @as(u128, wall) / @as(u128, rounds);
    return @intCast(@min(eta_val, std.math.maxInt(u64)));
}
