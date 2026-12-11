//! Answers session RPC requests against the core-addressed Session
//! (RA8EMU-735).
//!
//! Each route decodes one session_rpc message, makes the matching Session
//! call and encodes the reply. `run` and `step` reply once the run ends and
//! also queue a `stop` event, which `Host.poll` sends to a subscribed client
//! after any `uart` events the run produced (RA8EMU-758).

const api = @import("ra8_session").api;
const artifact_handlers = @import("../artifacts/handlers.zig");
const artifact_wire = @import("../artifacts/wire.zig");
const build = @import("../build.zig");
const build_wire = @import("../build_wire.zig");
const custodian = @import("../custodian.zig");
const custodian_wire = @import("../custodian_wire.zig");
const event_feed = @import("event_feed.zig");
const handlers = @import("handlers.zig");
const label = @import("label.zig");
const lcd_feed = @import("lcd_feed.zig");
const lifecycle = @import("lifecycle.zig");
const observer_guard = @import("observer_guard.zig");
const parts = @import("parts.zig");
const project = @import("../project.zig");
const project_wire = @import("../project_wire.zig");
const proto = @import("rpc.zig");
const rewind_feed = @import("rewind_feed.zig");
const rpc = @import("ra8_rpc_wire");
const session_advance = @import("advance.zig");
const session_backtrace = @import("backtrace.zig");
const session_branch = @import("branch.zig");
const session_camera = @import("camera.zig");
const session_chunks = @import("load_chunks.zig");
const session_cores = @import("cores.zig");
const session_diff = @import("diff.zig");
const session_disasm = @import("disasm.zig");
const session_files = @import("files.zig");
const session_folded = @import("folded.zig");
const session_input = @import("input.zig");
const session_intervene = @import("intervene.zig");
const session_locals = @import("locals.zig");
const session_map = @import("map.zig");
const session_marker = @import("nav_marker.zig");
pub const session_metrics = @import("metrics.zig");
const session_nav = @import("nav_handlers.zig");
const session_periph = @import("periph.zig");
const session_rcont = @import("rcont.zig");
const session_rewind_viewport = @import("rewind_viewport.zig");
const session_rtc = @import("rtc.zig");
const session_seek = @import("seek.zig");
const session_set_var = @import("set_var.zig");
const session_source_line = @import("source_line.zig");
const session_stack = @import("stack.zig");
const shell = @import("../shell.zig");
const shell_wire = @import("../shell_wire.zig");
const targets = @import("../targets.zig");
const targets_wire = @import("../targets_wire.zig");
const trace_feed = @import("trace_feed.zig");
const transport_mod = @import("ra8_session").transport;
const uart_feed = @import("uart_feed.zig");
const workspace = @import("../workspace.zig");
const workspace_watch = @import("../workspace_watch.zig");
const workspace_wire = @import("../workspace_wire.zig");

/// The framing library, for callers that only import the emulator.
pub const rpc_lib = rpc;

pub const Context = handlers.Context;
pub const app_codes = handlers.app_codes;
/// Release one connection's subscriptions, pending stop and lcd state (RA8EMU-1196).
pub const forget = handlers.forget;

const M = proto.Method;
const session_routes = .{
    .{ @backingInt(M.load), lifecycle.guard(.load, handlers.load) },
    .{ @backingInt(M.load_begin), lifecycle.guard(.load_begin, session_chunks.loadBegin) },
    .{ @backingInt(M.load_chunk), lifecycle.guard(.load_chunk, session_chunks.loadChunk) },
    .{ @backingInt(M.load_end), lifecycle.guard(.load_end, session_chunks.loadEnd) },
    .{ @backingInt(M.run), lifecycle.guard(.run, handlers.run) },
    .{ @backingInt(M.pause), lifecycle.guard(.pause, handlers.pause) },
    .{ @backingInt(M.step), lifecycle.guard(.step, handlers.step) },
    .{ @backingInt(M.set_speed), lifecycle.guard(.set_speed, handlers.setSpeed) },
    .{ @backingInt(M.read_register), lifecycle.guard(.read_register, handlers.readRegister) },
    .{ @backingInt(M.write_register), lifecycle.guard(.write_register, handlers.writeRegister) },
    .{ @backingInt(M.read_memory), lifecycle.guard(.read_memory, handlers.readMemory) },
    .{ @backingInt(M.disassemble), lifecycle.guard(.disassemble, session_disasm.read) },
    .{ @backingInt(M.write_memory), lifecycle.guard(.write_memory, handlers.writeMemory) },
    .{ @backingInt(M.set_breakpoint), lifecycle.guard(.set_breakpoint, handlers.setBreakpoint) },
    .{ @backingInt(M.set_breakpoint_name), lifecycle.guard(.set_breakpoint_name, handlers.setBreakpointNamed) },
    .{ @backingInt(M.clear_breakpoint), lifecycle.guard(.clear_breakpoint, handlers.clearBreakpoint) },
    .{ @backingInt(M.set_watchpoint), lifecycle.guard(.set_watchpoint, handlers.setWatchpoint) },
    .{ @backingInt(M.clear_watchpoint), lifecycle.guard(.clear_watchpoint, handlers.clearWatchpoint) },
    .{ @backingInt(M.subscribe), lifecycle.guard(.subscribe, handlers.subscribe) },
    .{ @backingInt(M.unsubscribe), lifecycle.guard(.unsubscribe, handlers.unsubscribe) },
    .{ @backingInt(M.now), lifecycle.guard(.now, handlers.now) },
    .{ @backingInt(M.interrupt), lifecycle.guard(.interrupt, handlers.interrupt) },
    .{ @backingInt(M.set_run_budget), lifecycle.guard(.set_run_budget, handlers.setRunBudget) },
    .{ @backingInt(M.remove_point), lifecycle.guard(.remove_point, handlers.removePoint) },
    .{ @backingInt(M.plug), lifecycle.guard(.plug, parts.plug) },
    .{ @backingInt(M.unplug), lifecycle.guard(.unplug, parts.unplug) },
    .{ @backingInt(M.set_fault), lifecycle.guard(.set_fault, parts.setFault) },
    .{ @backingInt(M.clear_fault), lifecycle.guard(.clear_fault, parts.clearFault) },
    .{ @backingInt(M.list_parts), lifecycle.guard(.list_parts, parts.listParts) },
    .{ @backingInt(M.board_parts), lifecycle.guard(.board_parts, parts.boardParts) },
    .{ @backingInt(M.set_camera_source), lifecycle.guard(.set_camera_source, session_camera.setCameraSource) },
    .{ @backingInt(M.map), lifecycle.guard(.map, session_map.map) },
    .{ @backingInt(M.stack), lifecycle.guard(.stack, session_stack.stack) },
    .{ @backingInt(M.backtrace), lifecycle.guard(.backtrace, session_backtrace.backtrace) },
    .{ @backingInt(M.source_line), lifecycle.guard(.source_line, session_source_line.sourceLine) },
    .{ @backingInt(M.locals), lifecycle.guard(.locals, session_locals.locals) },
    .{ @backingInt(M.locals_at), lifecycle.guard(.locals_at, session_locals.localsAt) },
    .{ @backingInt(M.periph), lifecycle.guard(.periph, session_periph.periph) },
    .{ @backingInt(M.folded), lifecycle.guard(.folded, session_folded.folded) },
    .{ @backingInt(M.set_profile_folded), lifecycle.guard(.set_profile_folded, session_folded.setProfileFolded) },
    .{ @backingInt(M.rtc), lifecycle.guard(.rtc, session_rtc.rtc) },
    .{ @backingInt(M.input), lifecycle.guard(.input, session_input.input) },
    .{ @backingInt(M.advance), lifecycle.guard(.advance, session_advance.advance) },
    .{ @backingInt(M.advance_async), lifecycle.guard(.advance_async, session_advance.advanceQueued) },
    .{ @backingInt(M.seek), lifecycle.guard(.seek, session_seek.seek) },
    .{ @backingInt(M.rcont), lifecycle.guard(.rcont, session_rcont.rcont) },
    .{ @backingInt(M.metrics), lifecycle.guard(.metrics, session_metrics.metrics) },
    .{ @backingInt(M.snapshot), lifecycle.guard(.snapshot, session_files.snapshot) },
    .{ @backingInt(M.restore), lifecycle.guard(.restore, session_files.restore) },
    .{ @backingInt(M.branch_list), lifecycle.guard(.branch_list, session_branch.branchList) },
    .{ @backingInt(M.branch_switch), lifecycle.guard(.branch_switch, session_branch.branchSwitch) },
    .{ @backingInt(M.branch_delete), lifecycle.guard(.branch_delete, session_branch.branchDelete) },
    .{ @backingInt(M.branch_confirm_fork), lifecycle.guard(.branch_confirm_fork, session_branch.branchConfirmFork) },
    .{ @backingInt(M.branch_cancel_fork), lifecycle.guard(.branch_cancel_fork, session_branch.branchCancelFork) },
    .{ @backingInt(M.branch_status), lifecycle.guard(.branch_status, session_branch.branchStatus) },
    .{ @backingInt(M.console_input), lifecycle.guard(.console_input, session_intervene.consoleInput) },
    .{ @backingInt(M.skip_bkpt), lifecycle.guard(.skip_bkpt, session_intervene.skipBkpt) },
    .{ @backingInt(M.undo_write), lifecycle.guard(.undo_write, session_intervene.undoWrite) },
    .{ @backingInt(M.reset_image), lifecycle.guard(.reset_image, session_intervene.resetImage) },
    .{ @backingInt(M.play), lifecycle.guard(.play, session_nav.play) },
    .{ @backingInt(M.nav_query), lifecycle.guard(.nav_query, session_nav.navQuery) },
    .{ @backingInt(M.marker_set), lifecycle.guard(.marker_set, session_marker.markerSet) },
    .{ @backingInt(M.bookmark_set), lifecycle.guard(.bookmark_set, session_nav.bookmarkSet) },
    .{ @backingInt(M.rewind_viewport_query), lifecycle.guard(.rewind_viewport_query, session_rewind_viewport.query) },
    .{ @backingInt(M.frame_status), lifecycle.guard(.frame_status, session_nav.frameStatus) },
    .{ @backingInt(M.diff), lifecycle.guard(.diff, session_diff.diff) },
    .{ @backingInt(M.set_var), lifecycle.guard(.set_var, session_set_var.setVar) },
    .{ @backingInt(M.label_set), lifecycle.guard(.label_set, label.set) },
    .{ @backingInt(M.local_label_set), lifecycle.guard(.local_label_set, label.setLocal) },
    .{ @backingInt(M.list_cores), lifecycle.guard(.list_cores, session_cores.listCores) },
    .{ @backingInt(M.disasm), lifecycle.guard(.disasm, session_disasm.disasm) },
    .{ @backingInt(M.step_back), lifecycle.guard(.step_back, session_intervene.stepBack) },
};

const all_routes = session_routes ++ lifecycle.routes ++ workspace.routes ++ build.routes ++ project.routes ++
    artifact_handlers.routes ++ targets.routes ++ shell.routes ++ custodian.routes;

pub const routes = observer_guard.wrapAll(all_routes);

pub const Server = rpc.Server(Context, proto.max_payload, routes);

/// One Host.poll drives an active transport job at most this much host
/// time, so a frame that answers a long advance stays a frame
/// (RA8EMU-1196, slice 14).
const pump_slice_ns: u64 = 10_000_000;

/// One served connection: the route table plus the events it owes.
pub const Host = struct {
    server: Server,

    /// `rx` buffers incoming frames and `context` must outlive the host.
    /// The connection starts with no subscriptions.
    pub fn init(wire: rpc.Transport, rx: []u8, context: *Context) Host {
        handlers.forget(context);
        // A host whose own loop pumps between frames advertises bit 15, so
        // its clients know `advance_async` queues and completes on the
        // transport topic (RA8EMU-1196, slice 14).
        var caps = proto.capabilities;
        if (context.lifecycle != null) caps |= proto.lifecycle_cap;
        if (context.transport_async) caps |= proto.transport_cap;
        if (context.workspace != null) caps |= workspace_wire.capability;
        const can_build = if (context.workspace_sync) |sync| sync.can_build else false;
        if (context.build_runner != null or can_build) caps |= build_wire.capability;
        if (context.project != null) caps |= project_wire.capability;
        if (context.artifacts != null) caps |= artifact_wire.capability;
        if (context.targets != null) caps |= targets_wire.capability;
        if (context.shell_manager != null) caps |= shell_wire.capability;
        if (context.custodian != null) caps |= custodian_wire.capability;
        if (context.read_only) caps |= proto.observer_cap;

        return .{ .server = Server.init(wire, rx, context, caps) };
    }

    pub fn deinit(self: *Host) void {
        handlers.forget(self.server.context);
    }

    /// Answer at most one frame, then send the UART bytes, the LCD dirty
    /// rectangles, the session events, the RTOS events and the stop event it
    /// produced, in that order.
    pub fn poll(self: *Host, tx: []u8) anyerror!rpc.Step {
        const context = self.server.context;
        const step = self.pollLocked(tx) catch |err| {
            if (context.lifecycle) |hooks| hooks.discardFn(hooks.context);
            return err;
        };
        if (context.session_change_pending) {
            context.lifecycle.?.commitFn(context.lifecycle.?.context);
            context.session_change_pending = false;
        }
        return step;
    }

    fn pollLocked(self: *Host, tx: []u8) anyerror!rpc.Step {
        const worker = self.server.context.worker;
        if (worker) |w| w.acquire();
        defer if (worker) |w| w.release();
        const step = try self.server.poll(tx);
        const context = self.server.context;
        if (context.artifacts) |service| if (service.pending != null) return step;
        if (context.session_change_pending) return step;
        try pumpFeeds(context, &self.server, tx);
        if (context.pending) |stopped| {
            context.pending = null;
            if (context.wants(stopped.core, .stop)) {
                try self.server.emit(proto.Stopped, @backingInt(proto.Topic.stop), stopped, tx);
            }
        }
        return step;
    }
};

/// Send everything the connection owes between frames: the UART bytes, the
/// LCD dirty rectangles, the session events, the RTOS events, and one
/// bounded pump of the transport plane's active job. `Host.poll` and the
/// native local GUI link (slice 15) both use this order.
pub fn pumpFeeds(context: *Context, server: anytype, tx: []u8) !void {
    try build.pump(context, server, tx);
    try targets.pump(context, server, tx);
    try workspace_watch.pump(context, server, tx);
    try shell.pump(context, server, tx);
    try custodian.pump(context, server, tx);
    if (context.session == null) return;
    try uart_feed.pump(context, server, tx);
    try lcd_feed.pump(context, server, tx);
    try event_feed.pump(context, server, tx);
    try trace_feed.pump(context, server, tx);
    try pumpTransport(context, server, tx);
    try rewind_feed.pump(context, server, tx);
}

/// Drive the transport's active job one bounded slice and report on the
/// transport topic (RA8EMU-1196, slice 14): a `TransportEvent` when a
/// command changed the plane's epoch, and the completion of the advance
/// this connection queued with `advance_async`, whether it finished or a
/// newer command preempted it.
const transport_progress_ns: u64 = 33_000_000;

pub fn pumpTransport(context: *Context, server: anytype, tx: []u8) !void {
    const plane = context.transport orelse return;
    if (context.session.?.persistent_recorder) |rec| try rec.maybeCommit(rec.now());
    const has_latched = if (context.worker) |w|
        w.latched_finished != null or w.latched_error != null
    else
        false;
    if (plane.job == null and context.advance_ticket == null and !has_latched) return;
    const wall = context.wall orelse return;
    const now = wall.nowFn(wall.context);
    const pumped = if (context.worker) |w|
        try w.takePumped()
    else
        try plane.pump(wall, now + pump_slice_ns);
    const subscriber = context.wants(.cpu0, .transport) or context.wants(.cpu1, .transport);
    if (pumped.finished == null) {
        try emitProgress(context, server, plane.job != null, now, pumped.report, subscriber, tx);
    }
    const ticket = context.advance_ticket orelse {
        if (pumped.finished) |fin| try emitFinished(context, server, pumped.report, fin, subscriber, tx);
        return;
    };
    if (pumped.finished) |fin| {
        if (fin.ticket == ticket) {
            const target = context.advance_target_ns;
            context.advance_ticket = null;
            context.advance_target_ns = 0;
            try emitTicketStop(context, server, pumped.report, fin, target, subscriber, tx);
            return;
        }
    }
    try emitPreempted(context, server, plane, pumped.report, ticket, subscriber, tx);
}

fn emitProgress(
    context: *Context,
    server: anytype,
    running: bool,
    now: u64,
    report: transport_mod.Report,
    subscriber: bool,
    tx: []u8,
) !void {
    if (!subscriber) return;
    const epoch_changed = report.epoch != context.transport_epoch;
    const due = running and now -| context.transport_last_emit_ns >= transport_progress_ns;
    if (!epoch_changed and !due) return;
    context.transport_epoch = report.epoch;
    context.transport_last_emit_ns = now;
    var event = eventOf(report, null);
    if (event.reached_ns == 0 and running) event.reached_ns = context.session.?.now() catch 0;
    try server.emit(proto.TransportEvent, @backingInt(proto.Topic.transport), event, tx);
}

fn emitFinished(
    context: *Context,
    server: anytype,
    report: transport_mod.Report,
    fin: transport_mod.Finished,
    subscriber: bool,
    tx: []u8,
) !void {
    const stop = handlers.stopped(context.session.?, coreOf(fin.core), fin.ended);
    if (fin.ended != .count) context.pending = stop;
    if (!subscriber) return;
    var event = eventOf(report, coreOf(fin.core));
    const now_ns = context.session.?.now() catch 0;
    event.finished = 1;
    if (event.reached_ns == 0) event.reached_ns = now_ns;
    event.to_ns = now_ns;
    event.reason = stop.reason;
    event.address = stop.address;
    try server.emit(proto.TransportEvent, @backingInt(proto.Topic.transport), event, tx);
}

fn emitTicketStop(
    context: *Context,
    server: anytype,
    report: transport_mod.Report,
    fin: transport_mod.Finished,
    target: u64,
    subscriber: bool,
    tx: []u8,
) !void {
    if (!subscriber) return;
    const stop = handlers.stopped(context.session.?, coreOf(fin.core), fin.ended);
    if (fin.ended != .count) context.pending = stop;
    var event = eventOf(report, coreOf(fin.core));
    event.finished = 1;
    event.from_ns = context.advance_from_ns;
    event.target_ns = target;
    event.to_ns = context.session.?.now() catch context.advance_from_ns;
    event.reason = stop.reason;
    event.address = stop.address;
    try server.emit(proto.TransportEvent, @backingInt(proto.Topic.transport), event, tx);
}

fn emitPreempted(
    context: *Context,
    server: anytype,
    plane: *transport_mod.Transport,
    report: transport_mod.Report,
    ticket: transport_mod.Ticket,
    subscriber: bool,
    tx: []u8,
) !void {
    const active = plane.job != null and plane.job.?.ticket == ticket;
    const newest = plane.done != null and plane.done.?.ticket == ticket;
    if (active or newest) return;
    const target = context.advance_target_ns;
    context.advance_ticket = null;
    context.advance_target_ns = 0;
    if (!subscriber) return;
    var event = eventOf(report, context.advance_core);
    event.finished = 1;
    event.from_ns = context.advance_from_ns;
    event.target_ns = target;
    event.to_ns = context.session.?.now() catch context.advance_from_ns;
    event.reason = .halt_requested;
    try server.emit(proto.TransportEvent, @backingInt(proto.Topic.transport), event, tx);
}

/// The wire form of one transport report; the completion fields stay zero
/// until the caller fills them for a finished job.
fn eventOf(report: transport_mod.Report, finished_core: ?proto.Core) proto.TransportEvent {
    return .{
        .epoch = report.epoch,
        .phase = @backingInt(report.phase),
        .target_ns = report.progress.target_ns orelse 0,
        .reached_ns = report.progress.reached_ns orelse 0,
        .slices = report.progress.slices,
        .finished = 0,
        .core = finished_core orelse .cpu0,
        .from_ns = 0,
        .to_ns = 0,
        .reason = .count,
        .address = 0,
    };
}

/// The wire's core for a session core.
fn coreOf(core: api.Core) proto.Core {
    return @fromBackingInt(@intCast(@backingInt(core)));
}
