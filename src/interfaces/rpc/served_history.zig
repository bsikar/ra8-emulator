//! History and choke point attachments for a served session (time-travel
//! design section 11).
//!
//! Attaches the router and branches.bin's sink, the opened image's frozen
//! root and identity, the new-history hook for program reloads, the bounded
//! queue for host traffic during rewinds, the C6 hold, and console stdin
//! routing through the fork router choke point.
const board = @import("ra8_board");
const history_validity = @import("history_validity.zig");

const std = @import("std");

const board_c6 = @import("ra8_session").board.recorded_c6;
const frame_tap = @import("ra8_session").history_frame_tap;
const history = @import("ra8_host").history;
const history_root = @import("ra8_session").history_root;
const history_segments = @import("history_segments.zig");
const late_marker = @import("ra8_session").history_late_marker;
const marker_store = @import("history_marker_store.zig");
const nav_marker = @import("session/nav_marker.zig");
const served_rewind = @import("served_rewind.zig");
const served_setup = @import("served_setup.zig");
const session_api = @import("ra8_session").api;
const session_async = @import("ra8_session").history_async_queue;
const session_async_traffic = @import("ra8_session").history_async_traffic;
const session_branch = @import("ra8_session").history_branch;
const session_feed = @import("ra8_session").history_nav_feed;
const session_fork = @import("ra8_session").history_fork_router;
const session_nav = @import("ra8_session").history_nav_index;
const session_smooth_rewind = @import("ra8_session").smooth_rewind;
const symbols = @import("ra8_session").symbols;
const target_model = @import("ra8_target_model");

/// The camera source a served session starts with; later changes are
/// recorded as interventions, and the frames it captures as boundaries.
const initial_camera = "gradient";

/// A fallible flush before a successful shutdown or session replacement.
pub fn flush(self: *served_setup.Served) !void {
    if (self.owner.session().persistent_recorder) |rec| try rec.force();
}

/// Binds the recording session's lines: router, graph sink, image root,
/// identities, new-history hook, bounded async queue, C6 hold, and console stdin.
pub fn attach(self: *served_setup.Served, allocator: std.mem.Allocator, board_profile: ?[]const u8) !void {
    self.context.ext.attach(allocator, self.io, &self.owner);
    errdefer self.context.ext.detach(allocator);
    if (self.history == null and self.ram_history == null) return;
    if (self.history) |b| if (b.reopened and b.root == null) return error.NoRoot;
    const session = self.owner.session();
    self.root = .{
        .media = self.media,
        .snapshot_version = history_validity.snapshot_version,
        .emulator_commit = history_validity.commit,
        .model_version = history_validity.model,
        .part = self.owner.board().desc().name,
        .board_profile = board_profile orelse board.profile.ek_ra8d2,
        .pace = .virtual,
        .camera = initial_camera,
        .camera_hash = history_root.identity(initial_camera),
        .elf0 = .{
            .identity = history_root.identity(self.owner.image().bytes),
            .bytes = self.owner.image().bytes,
        },
    };
    if (self.second) |cpu1| self.root.elf1 = .{ .identity = history_root.identity(cpu1.bytes), .bytes = cpu1.bytes };
    if (self.history) |b| if (b.root) |existing| try checkExistingRoot(existing, &self.root);
    session.attachRoot(&self.root);
    session.attachImageIdentity(.cpu0, self.root.elf0.identity);
    if (self.root.elf1) |image| session.attachImageIdentity(.cpu1, image.identity);
    session.attachNewHistory(.{ .context = self, .startFn = handleNewHistory });
    session.attachAsyncQueue(session_async.AsyncQueue.init(allocator, 0));
    self.owner.board().c6.wire.bridge.hold = .{ .context = session, .heldFn = hostHeld };
    try board_c6.attach(self.gpa, session, &self.owner.board().c6.wire.bridge);
    errdefer board_c6.release(&self.owner.board().c6.wire.bridge);
    self.owner.board().console_input.hook = .{ .context = session, .feedFn = routeConsoleStdin, .heldFn = hostHeld };
    try attachRouter(self, allocator);
    errdefer detachRamRouter(self, allocator);
    try attachNav(self, allocator);
}

fn attachRouter(self: *served_setup.Served, allocator: std.mem.Allocator) !void {
    const session = self.owner.session();
    if (self.history) |b| {
        session.attachForkRouter(&b.router);
        session.attachGraphSink(b.graph_sink);
        if (b.root == null) {
            b.root = self.root;
            try saveRoot(self.io, b.session.dir, allocator, &self.root);
        }
        return;
    }
    const graph = try allocator.create(session_branch.BranchGraph);
    errdefer allocator.destroy(graph);
    graph.* = try session_branch.BranchGraph.init(allocator);
    errdefer graph.deinit();
    const router = try allocator.create(session_fork.ForkRouter);
    errdefer allocator.destroy(router);
    router.* = session_fork.ForkRouter.init(allocator, graph);
    self.ram_graph = graph;
    self.ram_router = router;
    session.attachForkRouter(router);
}

fn detachRamRouter(self: *served_setup.Served, allocator: std.mem.Allocator) void {
    if (self.ram_router) |r| {
        r.deinit();
        allocator.destroy(r);
        self.ram_router = null;
    }
    if (self.ram_graph) |g| {
        g.deinit();
        allocator.destroy(g);
        self.ram_graph = null;
    }
}

pub fn attachNav(self: *served_setup.Served, allocator: std.mem.Allocator) !void {
    const nav = try allocator.create(session_nav.NavIndex);
    errdefer allocator.destroy(nav);
    nav.* = session_nav.NavIndex.init(allocator);
    errdefer nav.deinit();

    const rewind = try allocator.create(session_smooth_rewind.SmoothRewindEngine);
    errdefer allocator.destroy(rewind);
    rewind.* = session_smooth_rewind.SmoothRewindEngine.init(allocator, self.owner.session());
    errdefer rewind.deinit();

    errdefer {
        self.nav = null;
        self.rewind = null;
        self.owner.session().nav_index = null;
        self.owner.session().smooth_rewind = null;
        if (self.frames) |f| f.bindNav(null);
    }

    self.nav = nav;
    self.owner.session().nav_index = nav;
    self.rewind = rewind;
    self.owner.session().smooth_rewind = rewind;

    if (self.owner.session().window) |w| {
        rewind.attachWindow(w);
    }
    if (self.frames) |f| f.bindNav(nav);
    served_rewind.attach(self, rewind);
    if (self.frames) |f| {
        if (self.owner.session().fork_router) |router| router.switch_observer = .{
            .context = &f.tap,
            .switchedFn = &frame_tap.FrameTap.lineSwitched,
        };
    }

    const reopened = if (self.history) |b| b.reopened else false;
    // A reopened history already holds its first checkpoint.
    if (!reopened) {
        if (self.owner.session().live.checkpoints) |cp| try cp.checkpointNow();
    }

    const cur = self.owner.session().currentPosition();
    _ = nav.addFrame(cur, 0) catch |err| warnNav("boot frame", err);
    _ = nav.addIteration(cur) catch |err| warnNav("boot iteration", err);
    const boot_addr = symbols.addressOf(self.owner.image(), target_model.seam_symbols.reset_handler) orelse 0;
    _ = nav.addMarkerArrival("boot", boot_addr, cur) catch |err| warnNav("boot marker", err);
    nav.setBookmark("boot", cur) catch |err| warnNav("boot bookmark", err);
    attachMarkers(self, allocator, nav, reopened);
    attachFeed(self, allocator, nav);
}

fn warnNav(what: []const u8, err: anyerror) void {
    std.log.warn("history: nav index {s} not set: {s}", .{ what, @errorName(err) });
}

/// The run feeds the index as it goes: every closed round is an iteration,
/// semantic landmarks are auto-tagged with zero replay, and exceptions on
/// CPU0/CPU1 (plus ThreadX switches when present) are stamped with positions.
fn attachFeed(self: *served_setup.Served, allocator: std.mem.Allocator, nav: *session_nav.NavIndex) void {
    const session = self.owner.session();
    const feed = allocator.create(session_feed.NavFeed) catch return;
    feed.* = .{ .nav = nav, .session = session, .saved = self.owner.grid(), .slots = &self.owner.primaryCpu().slots };
    feed.base_slots = feed.slots.*;
    feed.bindImage(self.owner.image(), self.owner.primaryCpu());
    if (self.second) |cpu1| feed.slots1 = &cpu1.cpu().slots;
    self.feed = feed;
    if (session.live.checkpoints) |cp| cp.rounds = .{ .context = feed, .roundFn = &session_feed.NavFeed.onRound };
    const has_tx0 = symbols.addressOf(self.owner.image(), target_model.seam_symbols.tx_thread_current_ptr) != null;
    const armed0 = if (has_tx0) self.owner.traceIfRtos() else self.owner.traceExceptions();
    if (armed0) _ = self.owner.observeRtos(feed.observer());
    if (self.second) |cpu1| {
        const has_tx1 = if (cpu1.image) |img|
            symbols.addressOf(img, target_model.seam_symbols.tx_thread_current_ptr) != null
        else
            false;
        const armed1 = if (has_tx1) cpu1.traceIfRtos(&self.owner) else cpu1.traceExceptions(&self.owner);
        if (armed1) _ = cpu1.observeRtos(feed.observer());
    }
}

/// A reopened machine has never run, so it has no position to seek from.
/// Restoring the history's first checkpoint puts it on the line's grid.
fn standAtFirstCheckpoint(self: *served_setup.Served) void {
    const plane = self.owner.transport();
    const bridge = plane.history orelse return;
    const facts = bridge.facts(bridge.context) catch return;
    var first: ?@TypeOf(facts.checkpoints[0]) = null;
    for (facts.checkpoints) |c| {
        if (first == null or c.position.r < first.?.position.r) first = c;
    }
    const c = first orelse return;
    plane.restoreBase(.{ .checkpoint = .{ .id = c.id, .object = c.object, .position = c.position } }) catch |err| {
        std.log.warn("history: reopened session base restore failed: {s}", .{@errorName(err)});
    };
}

/// Binds the late-marker cache to the history's index space. A reopened
/// history loads its cached arrivals back, so `seek marker` needs no
/// replay, and has its recorded interventions due again from the start.
fn attachMarkers(
    self: *served_setup.Served,
    allocator: std.mem.Allocator,
    nav: *session_nav.NavIndex,
    reopened: bool,
) void {
    const bind = self.history orelse return;
    const cache = allocator.create(marker_store.MarkerStore) catch return;
    cache.* = .{ .gpa = allocator, .store = history.storage.Store.from(&bind.session) };
    self.markers = cache;
    self.context.nav.markers = cache.storage();
    if (!reopened) return;
    standAtFirstCheckpoint(self);
    const end = nav_marker.historyEnd(self.owner.transport());
    late_marker.loadInto(allocator, cache.storage(), nav_marker.cache_file, end, nav) catch |err| {
        warnNav("late markers", err);
    };
    const log = history_segments.readAll(allocator, cache.store) catch return;
    defer allocator.free(log);
    self.owner.session().loadReplayInterventions(log) catch |err| {
        std.log.warn("history: replay interventions not loaded: {s}", .{@errorName(err)});
    };
}

pub fn deinitNav(self: *served_setup.Served) void {
    self.context.ext.detach(self.gpa);
    if (self.owner.session().fork_router) |router| router.switch_observer = null;
    if (self.feed) |feed| {
        if (self.owner.session().live.checkpoints) |cp| cp.rounds = null;
        _ = self.owner.observeRtos(null);
        if (self.second) |cpu1| _ = cpu1.observeRtos(null);
        feed.deinit();
        self.gpa.destroy(feed);
        self.feed = null;
    }
    if (self.markers) |cache| {
        self.gpa.destroy(cache);
        self.markers = null;
        self.context.nav.markers = null;
    }
    if (self.rewind) |rewind| {
        rewind.deinit();
        self.gpa.destroy(rewind);
        self.rewind = null;
        self.owner.session().smooth_rewind = null;
        self.context.nav.warm_coverage = null;
    }
    if (self.nav) |nav| {
        nav.deinit();
        self.gpa.destroy(nav);
        self.nav = null;
        self.owner.session().nav_index = null;
    }
}

/// The C6 hold: host traffic waits while the session replays or stands
/// before the active line's recorded end.
pub fn hostHeld(context: *anyopaque) bool {
    const session: *session_api.Session = @ptrCast(@alignCast(context));
    return session.replaying or session_async_traffic.isCursorInPast(session);
}

/// Routes console keystrokes from stdin through the fork router choke point.
pub fn routeConsoleStdin(context: *anyopaque, bytes: []const u8) void {
    const session: *session_api.Session = @ptrCast(@alignCast(context));
    session.consoleInput(.cpu0, bytes) catch |err| {
        std.log.warn("history: recorded console input not replayed: {s}", .{@errorName(err)});
    };
}

/// A different program was loaded: marks the old history detached so its
/// branches.bin is never overwritten by the new program's line graph.
pub fn handleNewHistory(context: *anyopaque, core: session_api.Core, image_bytes: []const u8) anyerror!void {
    const self: *served_setup.Served = @ptrCast(@alignCast(context));
    _ = image_bytes;
    _ = core;
    if (self.history) |b| b.detached = true;
}

fn checkExistingRoot(existing: history_root.Root, current: *const history_root.Root) !void {
    if (!std.mem.eql(u8, existing.part, current.part)) return error.WrongPart;
    if (!std.mem.eql(u8, &existing.elf0.identity, &current.elf0.identity)) return error.ImageMismatch;
    if ((existing.elf1 == null) != (current.elf1 == null)) return error.ImageMismatch;
    if (existing.elf1) |image| {
        if (!std.mem.eql(u8, &image.identity, &current.elf1.?.identity)) return error.ImageMismatch;
    }
}

fn saveRoot(io: std.Io, dir: std.Io.Dir, allocator: std.mem.Allocator, r: *const history_root.Root) !void {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    defer buf.deinit();
    try history_root.encode(r, &buf.writer);
    const file = try dir.createFile(io, history.layout.files.root, .{ .truncate = true, .resolve_beneath = true });
    defer file.close(io);
    try file.writeStreamingAll(io, buf.written());
    try file.sync(io);
}
