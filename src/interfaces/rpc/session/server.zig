//! Answers session RPC requests against the core-addressed Session
//! (RA8EMU-735).
//!
//! Each route decodes one session_rpc message, makes the matching Session
//! call and encodes the reply. `run` and `step` reply once the run ends and
//! also queue a `stop` event, which `Host.poll` sends to a subscribed client
//! after any `uart` events the run produced (RA8EMU-758).

const std = @import("std");

const api = @import("ra8_session").api;
const artifact_handlers = @import("../artifacts/handlers.zig");
const artifact_wire = @import("../artifacts/wire.zig");
const build = @import("../build.zig");
const build_wire = @import("../build_wire.zig");
const catalog = @import("../catalog.zig");
const custodian = @import("../custodian.zig");
const custodian_wire = @import("../custodian_wire.zig");
const event_feed = @import("event_feed.zig");
const handlers = @import("handlers.zig");
const label = @import("label.zig");
const lcd_feed = @import("lcd_feed.zig");
const lifecycle = @import("lifecycle.zig");
const parts = @import("parts.zig");
const project = @import("../project.zig");
const project_wire = @import("../project_wire.zig");
const proto = @import("rpc.zig");
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");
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
    artifact_handlers.routes ++ targets.routes ++ shell.routes ++ custodian.routes ++ handlers.extension_routes;

pub const catalog_specs = catalog.buildCatalog(all_routes);
pub const routes = catalog.dispatchTable(catalog_specs);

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

/// Send everything the connection owes between frames (`Host.poll` and GUI).
fn pumpFeeds(context: *Context, server: anytype, tx: []u8) !void {
    if (!context.read_only) {
        try build.pump(context, server, tx);
        try targets.pump(context, server, tx);
        try workspace_watch.pump(context, server, tx);
        try shell.pump(context, server, tx);
        try custodian.pump(context, server, tx);
    }
    if (context.session == null) return;
    try uart_feed.pump(context, server, tx);
    try lcd_feed.pump(context, server, tx);
    try event_feed.pump(context, server, tx);
    try trace_feed.pump(context, server, tx);
    if (!context.read_only) try pumpTransport(context, server, tx);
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

test "a served session loads, runs to a breakpoint, pauses and answers register, memory and time reads" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = Machine{};
    var session: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var loader: LoadLog = .{};
    session.attachLoader(.{ .context = &loader, .loadFn = LoadLog.load });
    var base: timebase.TimeBase = .{};
    session.attachTimeBase(&base);
    var scratch: [64]u8 = undefined;
    var context: served.Context = .{ .session = &session, .scratch = &scratch };
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&context);

    _ = try reply(proto.Ack, try wire.call(proto.Load, .load, .{ .core = .cpu0, .image = "corpus" }));
    try std.testing.expectEqual(@as(usize, 1), loader.calls);
    try std.testing.expectEqualStrings("corpus", loader.last[0..loader.len]);

    const point = try reply(
        proto.U32,
        try wire.call(proto.Point, .set_breakpoint, .{ .core = .cpu0, .address = 0x0E }),
    );
    _ = try reply(proto.Ack, try wire.call(proto.Subscription, .subscribe, .{ .core = .cpu0, .topic = .stop }));
    _ = try reply(proto.Ack, try wire.call(proto.Run, .run, .{ .core = .cpu0, .mode = .run, .budget = 50 }));
    const stopped = wire.stop.?;
    try std.testing.expectEqual(proto.StopReason.breakpoint, stopped.reason);
    try std.testing.expectEqual(@as(u32, 0x0E), stopped.address);
    try std.testing.expectEqual(point.value, stopped.detail);

    _ = try reply(proto.Ack, try wire.call(proto.CoreOnly, .pause, .{ .core = .cpu0 }));
    const pc = try reply(
        proto.U32,
        try wire.call(proto.ReadRegister, .read_register, .{ .core = .cpu0, .register = .pc }),
    );
    try std.testing.expectEqual(@as(u32, 0x0E), pc.value);
    _ = try reply(
        proto.Ack,
        try wire.call(proto.WriteRegister, .write_register, .{ .core = .cpu0, .register = .r0, .value = 0x1234 }),
    );
    const r0 = try reply(
        proto.U32,
        try wire.call(proto.ReadRegister, .read_register, .{ .core = .cpu0, .register = .r0 }),
    );
    try std.testing.expectEqual(@as(u32, 0x1234), r0.value);

    const bytes = try reply(
        proto.Memory,
        try wire.call(proto.ReadMemory, .read_memory, .{ .core = .cpu0, .address = 0x08, .length = 2 }),
    );
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xBF }, bytes.bytes);
    const time = try reply(proto.U64, try wire.call(proto.Now, .now, .{ .core = .cpu0 }));
    try std.testing.expectEqual(@as(u64, 0), time.value);

    _ = try reply(proto.Ack, try wire.call(proto.PointId, .clear_breakpoint, .{ .core = .cpu0, .id = point.value }));
    _ = try reply(proto.Ack, try wire.call(proto.CoreOnly, .step, .{ .core = .cpu0 }));
    try std.testing.expectEqual(proto.StopReason.stepped, wire.stop.?.reason);
    try std.testing.expectEqual(@as(u32, 0x10), wire.stop.?.address);
}

test "the server refuses unknown methods, missing cores, oversized reads and stale point ids" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = Machine{};
    var session: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var scratch: [8]u8 = undefined;
    var context: served.Context = .{ .session = &session, .scratch = &scratch };
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&context);

    _ = try wire.client.callBytes(0x0200, &.{}, 0, wire.tx);
    try std.testing.expectEqual(@backingInt(rpc.Code.unknown_method), try refusal(try wire.finish()));
    const missing = try wire.call(proto.ReadRegister, .read_register, .{ .core = .cpu1, .register = .pc });
    try std.testing.expectEqual(served.app_codes.no_core, try refusal(missing));
    const long = try wire.call(proto.ReadMemory, .read_memory, .{ .core = .cpu0, .address = 0, .length = 9 });
    try std.testing.expectEqual(served.app_codes.too_long, try refusal(long));
    const stale = try wire.call(proto.PointId, .remove_point, .{ .core = .cpu0, .id = 7 });
    try std.testing.expectEqual(served.app_codes.refused, try refusal(stale));
    const no_time = try wire.call(proto.Now, .now, .{ .core = .cpu0 });
    try std.testing.expectEqual(served.app_codes.refused, try refusal(no_time));

    _ = try reply(proto.Ack, try wire.call(proto.Run, .run, .{ .core = .cpu0, .mode = .step, .budget = 0 }));
    try std.testing.expect(wire.stop == null);
}

fn sendUart(session: *api.Session, channel: u8, text: []const u8) void {
    sendUartAt(session, channel, text, 0);
}

/// Publishes `text` with byte i stamped `first_ns + i`.
fn sendUartAt(session: *api.Session, channel: u8, text: []const u8, first_ns: u64) void {
    for (text, 0..) |byte, i| {
        session.event_stream.publish(.{
            .core = .cpu0,
            .kind = .uart_byte,
            .virtual_ns = first_ns + i,
            .payload = .{ .uart = .{ .channel = channel, .byte = byte } },
        });
    }
}

test "uart bytes reach a client only while it subscribes, in order and before the stop" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = Machine{};
    var session: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var scratch: [8]u8 = undefined;
    var context: served.Context = .{ .session = &session, .scratch = &scratch };
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&context);
    const pc: proto.ReadRegister = .{ .core = .cpu0, .register = .pc };

    sendUart(&session, 3, "early");
    _ = try reply(proto.U32, try wire.call(proto.ReadRegister, .read_register, pc));
    try std.testing.expectEqual(@as(usize, 0), wire.uart.len);

    _ = try reply(proto.Ack, try wire.call(proto.Subscription, .subscribe, .{ .core = .cpu0, .topic = .uart }));
    _ = try reply(proto.Ack, try wire.call(proto.Subscription, .subscribe, .{ .core = .cpu0, .topic = .stop }));
    sendUart(&session, 3, "hi");
    sendUart(&session, 4, "!");
    _ = try reply(proto.Ack, try wire.call(proto.Run, .run, .{ .core = .cpu0, .mode = .step, .budget = 0 }));
    try std.testing.expectEqualStrings("hi!", wire.uart.slice());
    try std.testing.expectEqualSlices(u8, &.{ 3, 4 }, wire.channels.slice());
    try std.testing.expectEqualSlices(proto.Topic, &.{ .uart, .uart, .stop }, wire.topics.slice());

    _ = try reply(proto.Ack, try wire.call(proto.Subscription, .unsubscribe, .{ .core = .cpu0, .topic = .uart }));
    try std.testing.expect(context.uart_feed == null);
    sendUart(&session, 3, "late");
    _ = try reply(proto.U32, try wire.call(proto.ReadRegister, .read_register, pc));
    try std.testing.expectEqual(@as(usize, 0), wire.uart.len);
}

test "each uart event carries the virtual time of its run's last byte" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = Machine{};
    var session: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var scratch: [8]u8 = undefined;
    var context: served.Context = .{ .session = &session, .scratch = &scratch };
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&context);

    _ = try reply(proto.Ack, try wire.call(proto.Subscription, .subscribe, .{ .core = .cpu0, .topic = .uart }));
    sendUartAt(&session, 3, "ab", 100);
    sendUartAt(&session, 4, "c", 200);
    _ = try reply(proto.Ack, try wire.call(proto.Run, .run, .{ .core = .cpu0, .mode = .step, .budget = 0 }));
    try std.testing.expectEqualStrings("abc", wire.uart.slice());
    try std.testing.expectEqualSlices(u64, &.{ 101, 200 }, wire.stamps.slice());
}

test "part methods parse their spec, refuse a bad one and refuse a board with no hooks" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = Machine{};
    var session: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var scratch: [8]u8 = undefined;
    var context: served.Context = .{ .session = &session, .scratch = &scratch };
    const wire = try Wire.init(std.testing.allocator);
    defer wire.deinit();
    try wire.open(&context);

    const bad = @backingInt(rpc.Code.bad_args);
    const typo = try wire.call(proto.PartSpec, .plug, .{ .core = .cpu0, .text = "nosuch@i2c:riic@0x36" });
    try std.testing.expectEqual(bad, try refusal(typo));
    const no_mode = try wire.call(proto.PartSpec, .set_fault, .{ .core = .cpu0, .text = "@i2c:riic@0x36" });
    try std.testing.expectEqual(bad, try refusal(no_mode));
    const no_endpoint = try wire.call(proto.PartSpec, .unplug, .{ .core = .cpu0, .text = "riic" });
    try std.testing.expectEqual(bad, try refusal(no_endpoint));

    // A bare session has neither hook, so a well-formed spec is refused.
    const refused = served.app_codes.refused;
    const plug = try wire.call(proto.PartSpec, .plug, .{ .core = .cpu0, .text = "max17048@i2c:riic@0x36" });
    try std.testing.expectEqual(refused, try refusal(plug));
    const fault = try wire.call(proto.PartSpec, .set_fault, .{ .core = .cpu0, .text = "@i2c:riic@0x36=nack:2" });
    try std.testing.expectEqual(refused, try refusal(fault));
    const clear = try wire.call(proto.PartSpec, .clear_fault, .{ .core = .cpu0, .text = "i2c:riic@0x36" });
    try std.testing.expectEqual(refused, try refusal(clear));
}

test "observer route wrapper permits read-only calls and blocks mutating ops with err_read_only" {
    var scratch: [512]u8 = undefined;
    var ctx: Context = .{ .scratch = &scratch, .read_only = true };

    // Compile-time wrapped routes return err_read_only for mutating methods even when session == null.
    inline for (routes) |entry| {
        const id: u16 = entry[0];
        if (id == @backingInt(proto.Method.set_breakpoint)) {
            const out = entry[1](&ctx, .{ .core = .cpu0, .address = 0x1000 });
            try std.testing.expect(out == .err);
            try std.testing.expectEqual(proto.app_codes.err_read_only, @backingInt(out.err));
        }
        if (id == @backingInt(custodian_wire.Method.take)) {
            const out = entry[1](&ctx, .{
                .board_id = "b0",
                .duration_seconds = 60,
                .why = "human",
                .halt_preserved_human = 0,
            });
            try std.testing.expect(out == .err);
            try std.testing.expectEqual(proto.app_codes.err_read_only, @backingInt(out.err));
        }
    }

    // Host-workbench routes like custodian.overview are denied to read-only observers (RA8EMU-1504),
    // while pure emulator read-only routes (read_register) pass through to session dispatch.
    const overview_id: u16 = @backingInt(custodian_wire.Method.overview);
    inline for (routes) |entry| {
        if (entry[0] == overview_id) {
            const out = entry[1](&ctx, .{ .board_id = "" });
            try std.testing.expect(out == .err);
            try std.testing.expectEqual(proto.app_codes.err_read_only, @backingInt(out.err));
        } else if (entry[0] == @backingInt(proto.Method.read_register)) {
            const out = entry[1](&ctx, .{ .core = .cpu0, .register = .r0 });
            try std.testing.expect(out == .err);
            try std.testing.expectEqual(proto.app_codes.no_session, @backingInt(out.err));
        }
    }
}

const Bounded = ra8_chip.core.bounded.Bounded;
const bus = ra8_chip.core.cpu.bus;
const Cpu = ra8_chip.core.cpu.cpu.Cpu;
const Machine = ra8_session.stop_machine.Machine;
const timebase = ra8_chip.periph.clocks.timebase;
const served = @This();

/// Vector table (SP 0x40, reset 0x09) then nop, nop.w, nop at 0x08.
const Ram = struct {
    bytes: [256]u8 = @splat(0),

    fn init() Ram {
        var memory: Ram = .{};
        const code = [_]u8{ 0x40, 0, 0, 0, 0x09, 0, 0, 0, 0x00, 0xBF, 0xAF, 0xF3, 0x00, 0x80, 0x00, 0xBF, 0x80, 0xBA };
        @memcpy(memory.bytes[0..code.len], &code);
        return memory;
    }

    fn view(self: *Ram) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + bytes.len > self.bytes.len) return error.Unmapped;
        @memcpy(self.bytes[address..][0..bytes.len], bytes);
    }
};

const LoadLog = struct {
    calls: usize = 0,
    last: [16]u8 = undefined,
    len: usize = 0,

    fn load(context: *anyopaque, core: api.Core, image: []const u8) anyerror!void {
        _ = core;
        const self: *LoadLog = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.len = @min(image.len, self.last.len);
        @memcpy(self.last[0..self.len], image[0..self.len]);
    }
};

const Env = proto.Client.Env;

/// Both ends of one served connection, with buffers off the stack.
const Wire = struct {
    gpa: std.mem.Allocator,
    pipes: [2][]u8,
    rx: [2][]u8,
    tx: []u8,
    loop: rpc.Loopback = undefined,
    client: proto.Client = undefined,
    host: served.Host = undefined,
    /// The stop event the last call produced, if any.
    stop: ?proto.Stopped = null,
    /// UART bytes the last call's events carried, and the topics in arrival order.
    uart: Bounded(u8, 64) = .{},
    channels: Bounded(u8, 8) = .{},
    stamps: Bounded(u64, 8) = .{},
    topics: Bounded(proto.Topic, 8) = .{},

    fn init(gpa: std.mem.Allocator) !*Wire {
        const self = try gpa.create(Wire);
        self.* = .{ .gpa = gpa, .pipes = undefined, .rx = undefined, .tx = try gpa.alloc(u8, Env.max_frame) };
        for (&self.pipes) |*pipe| {
            pipe.* = try gpa.alloc(u8, 2 * Env.max_frame);
        }
        for (&self.rx) |*rx| {
            rx.* = try gpa.alloc(u8, 2 * Env.max_frame);
        }
        self.loop = rpc.Loopback.init(self.pipes[0], self.pipes[1]);
        return self;
    }

    fn deinit(self: *Wire) void {
        for (self.pipes ++ self.rx) |buffer| {
            self.gpa.free(buffer);
        }
        self.gpa.free(self.tx);
        self.gpa.destroy(self);
    }

    fn open(self: *Wire, context: *served.Context) !void {
        self.client = proto.Client.init(self.loop.a(), self.rx[0], proto.capabilities);
        self.host = served.Host.init(self.loop.b(), self.rx[1], context);
        try self.client.greet(self.tx);
        try std.testing.expectEqual(rpc.Step.greeted, try self.host.poll(self.tx));
        const ready = (try self.client.poll(self.tx)).?;
        try std.testing.expectEqual(proto.capabilities, ready.ready);
    }

    fn call(self: *Wire, comptime Args: type, method: proto.Method, args: Args) !Env.Result {
        _ = try self.client.call(Args, @backingInt(method), args, 0, self.tx);
        return self.finish();
    }

    fn finish(self: *Wire) !Env.Result {
        try std.testing.expectEqual(rpc.Step.answered, try self.host.poll(self.tx));
        self.stop = null;
        self.uart.len = 0;
        self.channels.len = 0;
        self.stamps.len = 0;
        self.topics.len = 0;
        var result: ?Env.Result = null;
        while (try self.client.poll(self.tx)) |incoming| {
            switch (incoming) {
                .response => |response| result = response.result,
                .event => |event| try self.record(event.topic, event.payload),
                .ready => return error.Unexpected,
            }
        }
        return result orelse error.NoResponse;
    }

    fn record(self: *Wire, topic: u16, payload: []const u8) !void {
        const known: proto.Topic = @fromBackingInt(@intCast(topic));
        try self.topics.append(known);
        switch (known) {
            .stop => self.stop = try proto.decode(proto.Stopped, payload),
            .uart => {
                const sent = try proto.decode(proto.Uart, payload);
                try std.testing.expectEqual(proto.Core.cpu0, sent.core);
                try self.channels.append(sent.channel);
                try self.stamps.append(sent.virtual_ns);
                try self.uart.appendSlice(sent.bytes);
            },
            else => return error.Unexpected,
        }
    }
};

fn reply(comptime T: type, result: Env.Result) !T {
    return switch (result) {
        .ok => |bytes| try proto.decode(T, bytes),
        .err => |code| {
            std.debug.print("refused with {d}\n", .{@backingInt(code)});
            return error.Refused;
        },
    };
}

fn refusal(result: Env.Result) !u16 {
    return switch (result) {
        .ok => error.Accepted,
        .err => |refused| @backingInt(refused),
    };
}
