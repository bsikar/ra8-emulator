//! Batched rewind viewport and warm-cache coverage RPC handler.
//! Returns cursor position, ReverseWindow status, visible checkpoints, warm
//! scrub/frame-cache spans, and downsampled tags/ISR/HIL ticks in <= 64 KiB.
const std = @import("std");

const handlers = @import("handlers.zig");
const nav_hooks = @import("nav_hooks.zig");
const rpc = @import("ra8_rpc_wire");
const session_mod = @import("ra8_session");
const wire = @import("rewind_viewport_wire.zig");

const history_replay = session_mod.history_replay;
const seek_engine = session_mod.history_seek_engine;

pub const Outcome = rpc.Outcome(wire.RewindViewportWire);

const auto_tag_names = [_][]const u8{
    "boot",
    "main_entered",
    "boot_done",
    "tz_jump_ns",
    "fault",
    "first_frame",
};

fn refuse() Outcome {
    return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
}

pub fn query(context: *handlers.Context, args: wire.RewindViewportQueryArgs) Outcome {
    const gpa = context.gpa orelse return refuse();
    const session = context.session orelse return refuse();
    return queryInner(gpa, context, session, args) catch refuse();
}

fn queryInner(
    gpa: std.mem.Allocator,
    context: *handlers.Context,
    session: *session_mod.api.Session,
    args: wire.RewindViewportQueryArgs,
) !Outcome {
    const cursor = session.currentPosition();
    const branch: u32 = if (args.use_active_branch != 0) cursor.branch else args.branch;
    const max_buckets: usize = std.math.clamp(
        if (args.max_ticks == 0) @as(usize, 256) else @as(usize, args.max_ticks),
        1,
        wire.max_ticks,
    );

    var flags: u8 = 0;
    const win_wire = readWindowStatus(session, &flags);
    var total_end_r: u64 = if (cursor.branch == branch) cursor.r else 0;
    if ((win_wire.has_bounds & wire.window_bound_end) != 0 and win_wire.end.branch == branch) {
        total_end_r = @max(total_end_r, win_wire.end.r);
    }
    total_end_r = @max(total_end_r, branchEndR(session, branch));
    const facts_opt = gatherFacts(context, branch, &flags, &total_end_r);

    const start_r = args.start_r;
    const end_r = if (args.end_r == 0) @max(total_end_r, start_r) else @max(args.end_r, start_r);

    var checkpoints: std.ArrayList(wire.CheckpointItem) = .empty;
    defer checkpoints.deinit(gpa);
    if (facts_opt) |facts| {
        try collectCheckpoints(gpa, context.nav.warm_coverage, facts.checkpoints, branch, start_r, end_r, &checkpoints);
    }

    var warm_spans: std.ArrayList(wire.WarmSpanItem) = .empty;
    defer warm_spans.deinit(gpa);
    try collectWarmSpans(gpa, context.nav.warm_coverage, win_wire, branch, &warm_spans);

    var tags: std.ArrayList(wire.TagItem) = .empty;
    defer tags.deinit(gpa);
    if (session.nav_index) |nav| {
        try collectTags(gpa, nav, branch, start_r, end_r, &tags);
    }

    var isr_ticks: std.ArrayList(wire.IsrTickItem) = .empty;
    defer isr_ticks.deinit(gpa);
    if (session.nav_index) |nav| {
        try collectIsrTicks(gpa, nav, branch, start_r, end_r, max_buckets, &isr_ticks);
    }

    var hil_ticks: std.ArrayList(wire.HilTickItem) = .empty;
    defer hil_ticks.deinit(gpa);
    try collectHilTicks(gpa, context, branch, start_r, end_r, max_buckets, &hil_ticks);

    var payload: wire.ViewportPayload = .{
        .flags = flags,
        .cursor = cursor,
        .viewport_branch = branch,
        .viewport_start_r = start_r,
        .viewport_end_r = end_r,
        .total_end_r = total_end_r,
        .window = win_wire,
        .checkpoints = checkpoints.items,
        .warm_spans = warm_spans.items,
        .tags = tags.items,
        .isr_ticks = isr_ticks.items,
        .hil_ticks = hil_ticks.items,
    };
    trimToCap(&payload);

    const cap = @min(context.scratch.len, wire.max_wire_bytes);
    var writer: std.Io.Writer = .fixed(context.scratch[0..cap]);
    try wire.encode(&writer, payload);
    return .{ .ok = .{ .bytes = writer.buffered() } };
}

fn branchEndR(session: *const session_mod.api.Session, branch: u32) u64 {
    const router = session.fork_router orelse return 0;
    const graph = router.graph orelse return 0;
    const b = graph.get(branch) orelse return 0;
    return b.recorded_end.r;
}

fn gatherFacts(
    context: *handlers.Context,
    branch: u32,
    flags: *u8,
    total_end_r: *u64,
) ?seek_engine.Facts {
    const plane = context.transport orelse return null;
    const bridge = plane.history orelse return null;
    const f = bridge.facts(bridge.context) catch return null;
    flags.* |= wire.flag_has_history;
    for (f.checkpoints) |cp| {
        if (cp.position.branch == branch) total_end_r.* = @max(total_end_r.*, cp.position.r);
    }
    return f;
}

fn readWindowStatus(session: *session_mod.api.Session, flags: *u8) wire.WindowStatusWire {
    const w = session.window orelse return .{};
    flags.* |= wire.flag_has_window;
    const st = w.status();
    var bounds: u8 = 0;
    if (st.start != null) bounds |= wire.window_bound_start;
    if (st.end != null) bounds |= wire.window_bound_end;
    if (st.at != null) bounds |= wire.window_bound_at;
    return .{
        .state = @intCast(@backingInt(st.state)),
        .has_bounds = bounds,
        .slots = st.slots,
        .cursor = st.cursor,
        .used_bytes = st.used_bytes,
        .budget_bytes = st.budget_bytes,
        .start = st.start orelse .{},
        .end = st.end orelse .{},
        .at = st.at orelse .{},
    };
}

fn collectCheckpoints(
    gpa: std.mem.Allocator,
    coverage: ?nav_hooks.WarmCoverage,
    all: []const seek_engine.Checkpoint,
    branch: u32,
    start_r: u64,
    end_r: u64,
    out: *std.ArrayList(wire.CheckpointItem),
) !void {
    var visible: std.ArrayList(wire.CheckpointItem) = .empty;
    defer visible.deinit(gpa);
    for (all) |cp| {
        if (cp.position.branch != branch or cp.position.r < start_r or cp.position.r > end_r) continue;
        const cp_flags: u8 = if (coverage) |cov| cov.checkpointFlagsFn(cov.context, cp.object) else 0;
        try visible.append(gpa, .{ .id = cp.id, .r = cp.position.r, .flags = cp_flags });
    }
    std.mem.sort(wire.CheckpointItem, visible.items, {}, cpLessThan);
    if (visible.items.len <= wire.max_checkpoints) {
        try out.appendSlice(gpa, visible.items);
        return;
    }
    const stride = (visible.items.len + wire.max_checkpoints - 1) / wire.max_checkpoints;
    var i: usize = 0;
    while (i < visible.items.len and out.items.len < wire.max_checkpoints) : (i += stride) {
        try out.append(gpa, visible.items[i]);
    }
}

fn cpLessThan(_: void, a: wire.CheckpointItem, b: wire.CheckpointItem) bool {
    return if (a.r != b.r) a.r < b.r else a.id < b.id;
}

fn collectWarmSpans(
    gpa: std.mem.Allocator,
    coverage: ?nav_hooks.WarmCoverage,
    win: wire.WindowStatusWire,
    branch: u32,
    out: *std.ArrayList(wire.WarmSpanItem),
) !void {
    if (coverage) |cov| {
        var raw: [wire.max_warm_spans]nav_hooks.WarmCoverage.Span = undefined;
        const n = cov.spansFn(cov.context, branch, &raw);
        for (raw[0..n]) |s| {
            if (out.items.len >= wire.max_warm_spans) break;
            const kind: wire.WarmSpanKind = switch (s.kind) {
                0 => .scrub_delta,
                1 => .frame_hot,
                2 => .frame_disk,
                else => .reverse_window,
            };
            try out.append(gpa, .{
                .kind = kind,
                .delta_count = s.delta_count,
                .checkpoint_id = s.checkpoint_id,
                .start_r = s.start_r,
                .end_r = s.end_r,
            });
        }
    }
    const has_win_span = (win.has_bounds & (wire.window_bound_start | wire.window_bound_end)) ==
        (wire.window_bound_start | wire.window_bound_end);
    if (win.state == 2 and has_win_span and win.start.branch == branch and out.items.len < wire.max_warm_spans) {
        try out.append(gpa, .{
            .kind = .reverse_window,
            .delta_count = @intCast(@min(win.slots, std.math.maxInt(u16))),
            .checkpoint_id = 0,
            .start_r = win.start.r,
            .end_r = win.end.r,
        });
    }
}

fn collectTags(
    gpa: std.mem.Allocator,
    nav: *const session_mod.history_nav_index.NavIndex,
    branch: u32,
    start_r: u64,
    end_r: u64,
    out: *std.ArrayList(wire.TagItem),
) !void {
    var it = nav.bookmarks.iterator();
    while (it.next()) |entry| {
        const pos = entry.value_ptr.*;
        if (pos.branch != branch or pos.r < start_r or pos.r > end_r) continue;
        const kind: wire.TagKind = if (isAutoTag(entry.key_ptr.*)) .auto_tag else .bookmark;
        try out.append(gpa, .{ .kind = kind, .name = entry.key_ptr.*, .position = pos });
    }
    std.mem.sort(wire.TagItem, out.items, {}, tagLessThan);
    if (out.items.len > wire.max_tags) out.shrinkRetainingCapacity(wire.max_tags);
}

fn isAutoTag(name: []const u8) bool {
    for (auto_tag_names) |tag| {
        if (std.mem.eql(u8, name, tag)) return true;
    }
    return false;
}

fn tagLessThan(_: void, a: wire.TagItem, b: wire.TagItem) bool {
    if (a.position.r != b.position.r) return a.position.r < b.position.r;
    if (a.position.o != b.position.o) return a.position.o < b.position.o;
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn bucketOf(r: u64, start_r: u64, span: u64, max_buckets: usize) usize {
    if (span == 0 or max_buckets <= 1) return 0;
    const rel: u128 = r - start_r;
    const idx = (rel * @as(u128, max_buckets)) / (@as(u128, span) + 1);
    return @intCast(@min(idx, max_buckets - 1));
}

fn foldIsrEvent(slot: *wire.IsrTickItem, ev: session_mod.history_nav_index.IsrTransition) void {
    if (slot.count == 0) {
        slot.r = ev.position.r;
        slot.core = ev.core;
    } else if (slot.core != ev.core) {
        slot.core = 2;
    }
    slot.count +|= 1;
    slot.exception = ev.exception;
    if (ev.exception >= 3 and ev.exception <= 7) slot.flags |= 1;
}

fn collectIsrTicks(
    gpa: std.mem.Allocator,
    nav: *const session_mod.history_nav_index.NavIndex,
    branch: u32,
    start_r: u64,
    end_r: u64,
    max_buckets: usize,
    out: *std.ArrayList(wire.IsrTickItem),
) !void {
    const span = end_r -| start_r;
    const buckets = try gpa.alloc(wire.IsrTickItem, max_buckets);
    defer gpa.free(buckets);
    @memset(buckets, .{ .r = 0, .count = 0, .exception = 0, .core = 0, .flags = 0 });
    for (nav.isr_transitions.items) |ev| {
        if (!ev.is_entry or ev.position.branch != branch) continue;
        if (ev.position.r < start_r or ev.position.r > end_r) continue;
        foldIsrEvent(&buckets[bucketOf(ev.position.r, start_r, span, max_buckets)], ev);
    }
    for (buckets) |slot| {
        if (slot.count > 0) try out.append(gpa, slot);
    }
}

const HilCollector = struct {
    branch: u32,
    start_r: u64,
    end_r: u64,
    span: u64,
    buckets: []wire.HilTickItem,

    fn visit(self: *HilCollector, entry: history_replay.Entry) anyerror!void {
        switch (entry) {
            .intervention => |rec| self.record(rec.header.position, @backingInt(rec.intervention.what), 0),
            .boundary => |rec| self.record(rec.header.position, @backingInt(rec.boundary.what), 1),
            else => {},
        }
    }

    fn record(self: *HilCollector, pos: wire.Position, what: u16, source: u8) void {
        if (pos.branch != self.branch or pos.r < self.start_r or pos.r > self.end_r) return;
        const idx = bucketOf(pos.r, self.start_r, self.span, self.buckets.len);
        var slot = &self.buckets[idx];
        if (slot.count == 0) slot.r = pos.r;
        slot.count +|= 1;
        slot.what = what;
        slot.source = source;
    }
};

fn collectHilTicks(
    gpa: std.mem.Allocator,
    context: *handlers.Context,
    branch: u32,
    start_r: u64,
    end_r: u64,
    max_buckets: usize,
    out: *std.ArrayList(wire.HilTickItem),
) !void {
    const plane = context.transport orelse return;
    const bridge = plane.history orelse return;
    const read_log = bridge.logBytes orelse return;
    const bytes = read_log(bridge.context) catch return;
    const buckets = try gpa.alloc(wire.HilTickItem, max_buckets);
    defer gpa.free(buckets);
    @memset(buckets, .{ .r = 0, .count = 0, .what = 0, .source = 0, .flags = 0 });
    var collector: HilCollector = .{
        .branch = branch,
        .start_r = start_r,
        .end_r = end_r,
        .span = end_r -| start_r,
        .buckets = buckets,
    };
    _ = history_replay.replay(bytes, &collector, HilCollector.visit) catch return;
    for (buckets) |slot| {
        if (slot.count > 0) try out.append(gpa, slot);
    }
}

fn trimToCap(payload: *wire.ViewportPayload) void {
    while (wire.encodedSize(payload.*) > wire.max_wire_bytes) {
        payload.flags |= wire.flag_truncated;
        if (payload.hil_ticks.len > 0) {
            payload.hil_ticks = payload.hil_ticks[0 .. payload.hil_ticks.len / 2];
        } else if (payload.isr_ticks.len > 0) {
            payload.isr_ticks = payload.isr_ticks[0 .. payload.isr_ticks.len / 2];
        } else if (payload.tags.len > 0) {
            payload.tags = payload.tags[0 .. payload.tags.len / 2];
        } else if (payload.checkpoints.len > 0) {
            payload.checkpoints = payload.checkpoints[0 .. payload.checkpoints.len / 2];
        } else if (payload.warm_spans.len > 0) {
            payload.warm_spans = payload.warm_spans[0 .. payload.warm_spans.len / 2];
        } else break;
    }
}
