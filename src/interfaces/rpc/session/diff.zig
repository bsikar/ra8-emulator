//! State diff RPC handler (Slice 23.5): compares the machine at two
//! checkpoints or arbitrary positions of the session's history without
//! perturbing live session state.
const split_module = @import("diff_target.zig");
const std = @import("std");

const diff_wire = @import("diff_wire.zig");
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const s = @import("ra8_session");

const api = s.api;
const branch_mod = s.history_branch;
const diff_engine = s.history_diff_engine;
const manifest_mod = s.history_manifest;
const object_id = s.history_object_id;
const position_mod = s.history_position;
const seek_engine = s.history_seek_engine;
const transport_mod = s.transport;

pub const DiffOutcome = rpc.Outcome(diff_wire.DiffWire);
const max_pages: usize = 200;

fn refuse() DiffOutcome {
    return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
}

const lineCheckpoints = split_module.lineCheckpoints;
const resolveSide = split_module.resolveSide;
const ResolvedSide = split_module.ResolvedSide;

const Blobs = struct {
    gpa: std.mem.Allocator,
    bridge: transport_mod.Bridge,
    owned: std.ArrayList([]u8) = .empty,
    ephemeral: std.AutoHashMap([16]u8, []const u8),

    fn init(gpa: std.mem.Allocator, bridge: transport_mod.Bridge) Blobs {
        return .{ .gpa = gpa, .bridge = bridge, .ephemeral = std.AutoHashMap([16]u8, []const u8).init(gpa) };
    }

    fn deinit(self: *Blobs) void {
        self.ephemeral.deinit();
        for (self.owned.items) |bytes| {
            self.gpa.free(bytes);
        }
        self.owned.deinit(self.gpa);
    }

    fn putMem(context: *anyopaque, id: object_id.ObjectId, bytes: []const u8) anyerror!void {
        const self: *Blobs = @ptrCast(@alignCast(context));
        if (self.ephemeral.contains(id.bytes)) return;
        const copy = try self.gpa.dupe(u8, bytes);
        errdefer self.gpa.free(copy);
        try self.owned.append(self.gpa, copy);
        try self.ephemeral.put(id.bytes, copy);
    }

    fn get(context: *anyopaque, id: object_id.ObjectId) ?[]const u8 {
        const self: *Blobs = @ptrCast(@alignCast(context));
        if (self.ephemeral.get(id.bytes)) |mem| return mem;
        var name: [object_id.ObjectId.hex_len]u8 = undefined;
        id.formatHex(&name);
        const bytes = self.read(&name) orelse return null;
        self.owned.append(self.gpa, bytes) catch {
            self.gpa.free(bytes);
            return null;
        };
        return bytes;
    }

    fn read(self: *Blobs, name: []const u8) ?[]u8 {
        const reader = self.bridge.readObject orelse return null;
        return reader(self.bridge.context, self.gpa, name) catch null;
    }

    fn manifest(self: *Blobs, cp: seek_engine.Checkpoint) ?manifest_mod.Manifest {
        const name = manifest_mod.objectName(cp.object);
        const bytes = self.read(&name) orelse return null;
        defer self.gpa.free(bytes);
        return manifest_mod.decode(self.gpa, bytes) catch null;
    }
};

const RoundHalt = struct {
    session: *api.Session,
    target_r: u64,

    fn onRound(ctx: *anyopaque, at: seek_engine.Position) void {
        const self: *RoundHalt = @ptrCast(@alignCast(ctx));
        if (at.r < self.target_r) return;
        if (self.session.live.checkpoints) |cp| cp.stop = null;
        self.session.live.machine.requestHalt();
    }
};

fn stepToward(
    session: *api.Session,
    core: api.Core,
    at: position_mod.Position,
    target: position_mod.Position,
) !api.Ended {
    if (at.r < target.r) {
        var halt: RoundHalt = .{ .session = session, .target_r = target.r };
        if (session.live.checkpoints) |cp| cp.stop = .{ .context = &halt, .roundFn = &RoundHalt.onRound };
        defer if (session.live.checkpoints) |cp| {
            cp.stop = null;
        };
        try session.setRunBudget(core, 0);
        return session.run(core, .cont);
    }
    if (at.phase == target.phase and target.o > at.o) {
        const dist = target.o - at.o;
        if (target.gap == .polled and dist == 1) return session.run(core, .step);
        try session.setRunBudget(core, if (target.gap == .polled) dist - 1 else dist);
        return session.run(core, .cont);
    }
    return session.run(core, .step);
}

fn restorePlannedBase(
    session: *api.Session,
    files: anytype,
    bridge: transport_mod.Bridge,
    saved_live: []const u8,
    saved_line: u32,
    planned: seek_engine.Plan,
) !u32 {
    switch (planned.base) {
        .current => {
            try files.readParts(saved_live, .{});
            if (session.fork_router) |r| r.switchActiveLine(saved_line);
            session.stampLine();
        },
        .checkpoint => |cp| {
            var obj_name: [32]u8 = undefined;
            transport_mod.objectName(cp.object, &obj_name);
            try bridge.restore(bridge.context, &obj_name);
        },
        .window => return error.UnsupportedBase,
    }
    var target_line = planned.target.branch;
    if (session.fork_router) |router| {
        if (router.graph) |g| if (g.canonicalize(saved_line, planned.target)) |_| {
            target_line = saved_line;
        } else |err| std.log.debug("diff: canonicalize skipped: {s}", .{@errorName(err)});
        router.switchActiveLine(target_line);
        session.stampLine();
    }
    if (bridge.logBytes) |read_log| {
        try session.loadReplayInterventions(try read_log(bridge.context));
        s.fork.checkAndApplyReplayIntervention(session) catch |err| std.log.warn("diff: {s}", .{@errorName(err)});
    }
    return target_line;
}

fn advanceToTarget(session: *api.Session, target: api.Position) !void {
    while (true) {
        const at = (session.grid orelse return error.NoGrid).at;
        const ord = session.comparePositions(at, target) catch return error.OtherLine;
        if (ord == .eq) return;
        if (ord == .gt) return error.OvershotTarget;
        switch (try stepToward(session, session.currentCore(), at, target)) {
            .count => {},
            .stop => |st| if (st != .stepped and st != .halt_requested) return error.UnexpectedStop,
            .core => return error.CoreFault,
        }
    }
}

fn capturePlanned(
    gpa: std.mem.Allocator,
    session: *api.Session,
    bridge: transport_mod.Bridge,
    saved_live: []const u8,
    saved_line: u32,
    planned: seek_engine.Plan,
    blobs: *Blobs,
) !manifest_mod.Manifest {
    const files = (session.history orelse return error.NoHistory).files;
    const target_line = try restorePlannedBase(session, files, bridge, saved_live, saved_line, planned);
    try advanceToTarget(session, planned.target);
    var pos = (session.grid orelse return error.NoGrid).at;
    pos.branch = target_line;
    if (session.fork_router) |r| if (r.graph) |g| {
        pos = g.canonicalize(target_line, pos) catch pos;
    };
    var engine = s.history_checkpoint_engine.CheckpointEngine.init(gpa);
    defer engine.deinit();
    var dirty = try s.history_dirty_pages.DirtyPages.init(gpa);
    defer dirty.deinit();
    return (try engine.captureFromFiles(files, &dirty, null, pos, 0, null, .{
        .context = blobs,
        .putFn = &Blobs.putMem,
    }, null)).manifest;
}

fn restoreFailed(what: []const u8, err: anyerror) void {
    std.log.err("diff: restoring the {s} failed: {s}", .{ what, @errorName(err) });
}

fn captureReadOnly(
    gpa: std.mem.Allocator,
    session: *api.Session,
    bridge: transport_mod.Bridge,
    side_a: ResolvedSide,
    side_b: ResolvedSide,
    blobs: *Blobs,
    man_a: *?manifest_mod.Manifest,
    man_b: *?manifest_mod.Manifest,
) !void {
    const files = (session.history orelse return error.NoHistory).files;
    var saved_live: std.Io.Writer.Allocating = try .initCapacity(gpa, 65536);
    defer saved_live.deinit();
    try files.writeTo(&saved_live.writer);
    const saved = .{
        .obs = files.store.observer,
        .win = session.window,
        .win_drv = session.window_driver,
        .nav = session.nav_index,
        .rounds = if (session.live.checkpoints) |cp| cp.rounds else null,
        .stop = if (session.live.checkpoints) |cp| cp.stop else null,
        .replaying = session.replaying,
        .fail = session.replay_failure,
        .line = if (session.fork_router) |r| r.active_line else 0,
        .grid_b = if (session.grid) |g| g.at.branch else 0,
        .budget = transport_mod.budgetOf(session, .cpu0),
        .breaks = session.live.machine.breaks,
        .watches = session.live.machine.watches,
    };
    files.store.observer = null;
    session.window = null;
    session.window_driver = null;
    session.nav_index = null;
    if (session.live.checkpoints) |cp| {
        cp.rounds = null;
        cp.stop = null;
    }
    session.live.machine.breaks = .{};
    session.live.machine.watches = .{};
    session.setReplaying(true);
    defer {
        s.history_replay_feeder.release(session);
        files.readParts(saved_live.written(), .{}) catch |err| restoreFailed("live session", err);
        if (session.fork_router) |r| r.switchActiveLine(saved.line);
        if (session.grid) |g| @constCast(g).at.branch = saved.grid_b;
        session.setRunBudget(.cpu0, saved.budget) catch |err| restoreFailed("run budget", err);
        session.live.machine.breaks = saved.breaks;
        session.live.machine.watches = saved.watches;
        if (session.live.checkpoints) |cp| {
            cp.rounds = saved.rounds;
            cp.stop = saved.stop;
        }
        session.window = saved.win;
        session.window_driver = saved.win_drv;
        session.nav_index = saved.nav;
        session.replay_failure = saved.fail;
        session.setReplaying(saved.replaying);
        files.store.observer = saved.obs;
    }
    if (side_a == .plan) man_a.* = try capturePlanned(
        gpa,
        session,
        bridge,
        saved_live.written(),
        saved.line,
        side_a.plan,
        blobs,
    );
    if (side_b == .plan) man_b.* = try capturePlanned(
        gpa,
        session,
        bridge,
        saved_live.written(),
        saved.line,
        side_b.plan,
        blobs,
    );
}

fn resolveOrder(facts: seek_engine.Facts, a: position_mod.Position, b: position_mod.Position) diff_wire.LineOrder {
    if (facts.graph) |graph| {
        const leaf = if (graph.isAncestorOrSelf(a.branch, b.branch))
            b.branch
        else if (graph.isAncestorOrSelf(b.branch, a.branch))
            a.branch
        else
            return .other_line;
        const ok_a = (split_module.chainRank(graph, leaf, a) catch null) != null;
        const ok_b = (split_module.chainRank(graph, leaf, b) catch null) != null;
        if (ok_a and ok_b) return diff_wire.LineOrder.fromMathOrder(branch_mod.scalarOrder(a, b));
        return if (graph.compare(a, b)) |ord| diff_wire.LineOrder.fromMathOrder(ord) else |_| .other_line;
    }
    return if (position_mod.compare(a, b)) |ord| diff_wire.LineOrder.fromMathOrder(ord) else |_| .other_line;
}

pub fn diff(context: *handlers.Context, args: proto.DiffArgs) DiffOutcome {
    const gpa = context.gpa orelse return refuse();
    const plane = context.transport orelse return refuse();
    if (plane.busy() != null) return refuse();
    const bridge = plane.history orelse return refuse();
    var facts = bridge.facts(bridge.context) catch return refuse();
    if (context.session.?.fork_router) |router| {
        facts.graph = router.graph;
        facts.active_line = router.active_line;
    }
    if (context.session.?.nav_index) |nav| facts.nav = nav;
    const cursor = context.session.?.currentPosition();
    const line = lineCheckpoints(gpa, facts, cursor.branch) catch return refuse();
    defer gpa.free(line);
    const side_a = resolveSide(gpa, line, facts, args.a, cursor) orelse return refuse();
    const side_b = resolveSide(gpa, line, facts, args.b, cursor) orelse return refuse();

    var blobs = Blobs.init(gpa, bridge);
    defer blobs.deinit();
    var man_a: ?manifest_mod.Manifest = if (side_a == .checkpoint)
        blobs.manifest(side_a.checkpoint) orelse return refuse()
    else
        null;
    defer if (man_a) |*m| m.deinit(gpa);
    var man_b: ?manifest_mod.Manifest = if (side_b == .checkpoint)
        blobs.manifest(side_b.checkpoint) orelse return refuse()
    else
        null;
    defer if (man_b) |*m| m.deinit(gpa);
    if (side_a == .plan or side_b == .plan) {
        captureReadOnly(gpa, context.session.?, bridge, side_a, side_b, &blobs, &man_a, &man_b) catch return refuse();
    }
    var result = diff_engine.diffManifests(
        gpa,
        &(man_a orelse return refuse()),
        &(man_b orelse return refuse()),
        &Blobs.get,
        &blobs,
    ) catch return refuse();
    defer result.deinit(gpa);
    return encode(
        context,
        @intCast(@min(line.len, std.math.maxInt(u16))),
        resolveOrder(facts, result.pos_a, result.pos_b),
        &result,
    ) catch refuse();
}

fn encode(
    context: *handlers.Context,
    frames: u16,
    order: diff_wire.LineOrder,
    result: *const diff_engine.DiffResult,
) !DiffOutcome {
    const gpa = context.gpa.?;
    var regs: std.ArrayList(diff_wire.RegItem) = .empty;
    defer regs.deinit(gpa);
    for (result.cpu0_regs) |r| {
        try regs.append(gpa, .{ .core = 0, .name = r.name, .val_a = r.val_a, .val_b = r.val_b });
    }
    for (result.cpu1_regs) |r| {
        try regs.append(gpa, .{ .core = 1, .name = r.name, .val_a = r.val_a, .val_b = r.val_b });
    }
    var pages: std.ArrayList(diff_wire.PageItem) = .empty;
    defer pages.deinit(gpa);
    for (result.pages[0..@min(result.pages.len, max_pages)]) |p| {
        try pages.append(gpa, .{
            .space = @backingInt(p.space),
            .page_index = p.page_index,
            .address = p.address,
            .has_a = @intFromBool(p.obj_a != null),
            .obj_a = if (p.obj_a) |o| o.bytes else @splat(0),
            .has_b = @intFromBool(p.obj_b != null),
            .obj_b = if (p.obj_b) |o| o.bytes else @splat(0),
        });
    }
    var periphs: std.ArrayList(diff_wire.PeriphItem) = .empty;
    defer periphs.deinit(gpa);
    for (result.periphs) |p| {
        try periphs.append(
            gpa,
            .{
                .unit = p.unit,
                .offset = p.offset,
                .old_val = p.old_val,
                .new_val = p.new_val,
                .changed_bytes = p.changed_bytes,
            },
        );
    }
    var writer: std.Io.Writer = .fixed(context.scratch);
    try diff_wire.encodeSidesOrdered(
        &writer,
        frames,
        .fromPosition(result.pos_a),
        .fromPosition(result.pos_b),
        order,
        regs.items,
        pages.items,
        periphs.items,
    );
    return .{ .ok = .{ .bytes = writer.buffered() } };
}
