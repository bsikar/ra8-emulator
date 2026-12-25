//! Session RPC handlers and per-connection resources.
const std = @import("std");

const api = @import("ra8_session").api;
const artifact_service = @import("../artifacts/service.zig");
const artifact_transfer = @import("../artifacts/transfer.zig");
const audit = @import("../audit.zig");
const board_lib = @import("ra8_board");
const capabilities = @import("capabilities.zig");
const cores = @import("cores.zig");
const coverage_handlers = @import("coverage_handlers.zig");
const custodian_rpc = @import("../custodian.zig");
const ext_catalog = @import("ext_catalog.zig");
const ext_console = @import("ext_console.zig");
const host = @import("ra8_host");
const lab_handlers = @import("lab_handlers.zig");
const lease = @import("../lease.zig");
const lifecycle = @import("lifecycle.zig");
const load_chunks = @import("load_chunks.zig");
const metrics = @import("metrics.zig");
const nav_hooks = @import("nav_hooks.zig");
const proto = @import("rpc.zig");
const region_map = @import("ra8_session").region.map;
const rpc = @import("ra8_rpc_wire");
const served_worker = @import("../served_worker.zig");
const session_lib = @import("ra8_session");
const session_rtc = @import("ra8_session").rtc;
const session_symbols = @import("ra8_session").symbols;
const source_spec = @import("ra8_host").camera.source_spec;
const stopped_wire = @import("stopped.zig");
const subscriptions = @import("subscriptions.zig");
const target_progress = @import("../target_progress.zig");
const transport_mod = @import("ra8_session").transport;
const workspace_watch = @import("../workspace_watch.zig");

/// The refusal codes live with the wire: both ends agree on them.
pub const app_codes = proto.app_codes;
pub const coverage = coverage_handlers;
pub const Coverage = coverage_handlers.Coverage;
pub const lab = lab_handlers;
pub const Lab = lab_handlers.Lab;
pub const extension_routes = coverage_handlers.routes ++ lab_handlers.routes ++ ext_catalog.dispatch_routes;

/// Writes the fitted parts as `MODEL@ENDPOINT` lines; sets a camera source.
pub const Camera = struct {
    context: *anyopaque,
    setFn: *const fn (*anyopaque, source_spec.Spec) anyerror!void,
};

/// Writes a core's memory map: core index, JSON or text.
pub const Mapping = struct {
    context: *anyopaque,
    mapFn: *const fn (*anyopaque, usize, bool, []u8) anyerror![]const u8,
    /// A core's last loaded image's main stack reservation.
    stackFn: ?*const fn (*anyopaque, usize) ?region_map.Stack = null,
    /// A core's last loaded image, for backtrace names.
    imageFn: ?*const fn (*anyopaque, usize) ?session_symbols.Image = null,
};

/// Writes peripheral blocks or one block's registers.
pub const Peripherals = struct {
    context: *anyopaque,
    listFn: *const fn (*anyopaque, usize, []const u8, bool, []u8) anyerror![]const u8,
};

/// Folds stacks; error.NothingSampled on an empty window/thread.
pub const Folding = struct {
    context: *anyopaque,
    foldFn: *const fn (*anyopaque, usize, ?u32, u64, u64, []u8) anyerror![]const u8,
};

pub const ProfileToggle = struct {
    context: *anyopaque,
    setFn: *const fn (*anyopaque, bool, u32) anyerror!void,
};

pub const WorkspaceSync = struct {
    context: *anyopaque,
    can_build: bool = false,
    syncFn: *const fn (*anyopaque, *Context) void,
};

pub const Listing = struct {
    context: *anyopaque,
    listFn: *const fn (*anyopaque, []u8) anyerror![]const u8,
};

/// Turns RTOS tracing on; reads names from TX_THREAD.
pub const TraceOn = struct {
    context: *anyopaque,
    onFn: *const fn (*anyopaque) bool,
};

pub const ThreadNames = struct {
    context: *anyopaque,
    nameFn: *const fn (*anyopaque, usize, u32, []u8) ?[]const u8,
};

/// The dirty rectangle an lcd_dirty feed holds between sends.
pub const LcdDue = struct { rect: api.Event.Rect, virtual_ns: u64 };

/// The host clock for the lcd_dirty rate.
pub const HostClock = struct {
    context: *anyopaque,
    nowFn: *const fn (*anyopaque) u64,
};

const topic_count = @typeInfo(proto.Topic).@"enum".field_names.len;

pub const Context = struct {
    session: ?*api.Session = null,
    lifecycle: ?lifecycle.Hooks = null,
    session_change_pending: bool = false,
    read_only: bool = false,
    principal: capabilities.Principal = .{},
    lease_manager: ?*lease.Manager = null,
    audit_log: ?*audit.Log = null,
    quota_tracker: audit.QuotaTracker = .{},
    expected_epoch: ?u64 = null,
    targets: ?*host.targets.Registry = null,
    artifacts: ?*artifact_service.Service = null,
    artifact_transfer: artifact_transfer.Transfer = .{},
    project: ?*host.project.Project = null,
    project_base_workspace: ?*host.workspace.Workspace = null,
    project_base_runner: ?*host.build.Runner = null,
    workspace: ?*host.workspace.Workspace = null,
    workspace_registry: ?*host.workspace.Registry = null,
    workspace_sync: ?WorkspaceSync = null,
    workspace_watches: workspace_watch.Table = .{},
    build_runner: ?*host.build.Runner = null,
    custodian: ?*custodian_rpc.Bridge = null,
    shell_manager: ?*host.shell.Manager = null,
    build_id: u64 = 0,
    build_completion_sent: bool = false,
    /// Holds read_memory replies; its length caps one read.
    scratch: []u8,
    /// The last run's stop, until Host.poll sends it.
    pending: ?proto.Stopped = null,
    /// Subscribed topics per core, one bit per Topic in declaration order.
    topics: [2]u8 = .{ 0, 0 },
    /// The event-stream queue UART bytes are read from for the uart topic.
    uart_feed: ?usize = null,
    /// The event-stream queue panel refreshes are read from for lcd_dirty.
    lcd_feed: ?usize = null,
    /// Each core's lcd_dirty fps; zero is every frame.
    lcd_rate: [2]u16 = .{ 0, 0 },
    /// The dirty rectangle a rate-limited lcd_dirty subscriber holds between sends.
    lcd_pending: [2]?LcdDue = .{ null, null },
    /// Host time of the last lcd_dirty send per core.
    lcd_last_ns: [2]u64 = .{ 0, 0 },
    /// Captures skipped while no lcd_dirty subscriber was due.
    lcd_holds: u32 = 0,
    /// The host clock for the lcd_dirty rate; none means every pass.
    host_clock: ?HostClock = null,
    /// The metrics request's host sampler and per-core load windows.
    metrics_state: metrics.State = .{},
    /// The event-stream queue read for the session topic.
    session_feed: ?usize = null,
    /// The event-stream queue read for the trace topic.
    trace_feed: ?usize = null,
    chunks: load_chunks.Assembler = .{}, // in-flight chunked load
    target_flash: target_progress.State = .{}, // hardware flash chunks + stage ring
    /// Owns captured panel frames; null, or no display, refuses lcd_dirty.
    gpa: ?std.mem.Allocator = null,
    /// The run file's snapshot and restore, when the server has one.
    state: ?session_lib.board.state.Hook = null,
    listing: ?Listing = null, // fitted parts; null refuses list_parts
    board_profile: ?*const board_lib.profile.Profile = null, // board_parts
    camera: ?Camera = null, // camera source; null refuses set_camera_source
    /// Writes the memory map for `map`; null refuses it.
    mapping: ?Mapping = null,
    /// Lists peripheral blocks and registers for `periph`; a server without one refuses it.
    peripherals: ?Peripherals = null,
    /// Folds sampled stacks for `folded`; a server that samples none refuses it.
    folding: ?Folding = null,
    profile_toggle: ?ProfileToggle = null,
    clock: ?session_rtc.Clock = null, // rtc counters; null refuses `rtc`
    /// Loaded ThreadX modules' symbols, asked before the image's.
    modules: ?*session_lib.rtos_modules.debug.Table = null,
    /// Turns RTOS tracing on when a client first wants the trace topic.
    trace_on: ?TraceOn = null,
    /// Reads a thread's name for the trace topic.
    thread_names: ?ThreadNames = null,
    /// The host's transport, when it owns one, so front ends preempt jobs.
    transport: ?*transport_mod.Transport = null,
    /// The wall the transport's blocking finish reads against.
    wall: ?transport_mod.Wall = null,
    /// Dedicated execution worker owning continuous `plane.pump` slices.
    worker: ?*served_worker.Worker = null,
    /// True when this host pumps between frames, so advances queue.
    transport_async: bool = false,
    /// This connection's queued advance; null once ended or preempted.
    advance_ticket: ?transport_mod.Ticket = null,
    /// Where that advance began, for the completion's `from_ns`.
    advance_from_ns: u64 = 0,
    /// Where that advance aims, for the completion's `target_ns`.
    advance_target_ns: u64 = 0,
    advance_core: proto.Core = .cpu0,
    transport_epoch: u64 = 0, // epoch last reported on the transport topic
    transport_last_emit_ns: u64 = 0,
    nav: nav_hooks.Hooks = .{}, // application hooks of the navigation requests
    coverage: ?Coverage = null,
    lab: ?Lab = null,
    ext: ext_console.Ext = .{},

    pub fn wants(self: *const Context, of: proto.Core, topic: proto.Topic) bool {
        return self.topics[@backingInt(of)] & bit(topic) != 0;
    }
};

fn bit(topic: proto.Topic) u8 {
    const index = @backingInt(topic) - @backingInt(proto.Topic.stop);
    std.debug.assert(index < topic_count);
    return @as(u8, 1) << @intCast(index);
}

pub const Ack = rpc.Outcome(proto.Ack);
const ack: Ack = .{ .ok = .{ .accepted = 1 } };

fn code(value: u16) rpc.Code {
    return @fromBackingInt(@intCast(value));
}

fn refuse(comptime Reply: type, err: anyerror) rpc.Outcome(Reply) {
    if (err == error.CoreNotAttached or err == error.AbsentCore) return .{ .err = code(app_codes.no_core) };
    return .{ .err = code(app_codes.refused) };
}

pub fn core(of: proto.Core) api.Core {
    return @fromBackingInt(@intCast(@backingInt(of)));
}

fn register(of: proto.Register) ?api.Register {
    return std.meta.stringToEnum(api.Register, @tagName(of));
}

pub fn load(context: *Context, args: proto.Load) Ack {
    if (context.lifecycle != null and args.core == .cpu0) {
        return lifecycle.load(context, args.image);
    }
    if (context.session == null) return .{ .err = code(app_codes.no_session) };
    if (context.transport) |plane| plane.cancel();
    context.session.?.load(core(args.core), args.image) catch |err| return refuse(proto.Ack, err);
    return ack;
}

pub fn run(context: *Context, args: proto.Run) Ack {
    if (context.transport) |plane| plane.cancel();
    const session = context.session.?;
    if (args.budget != 0) {
        session.setRunBudget(core(args.core), args.budget) catch |err| return refuse(proto.Ack, err);
    }
    const mode = std.meta.stringToEnum(api.Run, @tagName(args.mode)) orelse return .{ .err = .bad_args };
    const ended = session.run(core(args.core), mode) catch |err| return refuse(proto.Ack, err);
    context.pending = reported(session, args.core, ended);
    return ack;
}

pub fn step(context: *Context, args: proto.CoreOnly) Ack {
    return run(context, .{ .core = args.core, .mode = .step, .budget = 0 });
}

pub fn pause(context: *Context, args: proto.CoreOnly) Ack {
    if (context.transport) |plane| _ = plane.command(.pause) catch plane.cancel();
    context.session.?.pause(core(args.core)) catch |err| return refuse(proto.Ack, err);
    return ack;
}

/// Thousandths of the default rate; zero is `max`, the unpaced speed.
pub fn setSpeed(context: *Context, args: proto.SetSpeed) Ack {
    const which = core(args.core);
    const factor: ?f64 = if (args.milli == 0) null else @as(f64, @floatFromInt(args.milli)) / 1000.0;
    context.session.?.setSpeed(which, factor) catch |err| return refuse(proto.Ack, err);
    capActivePlayBudget(context, which, factor) catch |err| return refuse(proto.Ack, err);
    return ack;
}

fn capActivePlayBudget(context: *Context, which: api.Core, factor: ?f64) !void {
    const plane = context.transport orelse return;
    const job = &(plane.job orelse return);
    if (job.kind != .play or job.dir != .fwd) return;
    const capped = @min(
        transport_mod.budgetOf(context.session.?, which),
        session_lib.transport_play.max_slice_budget,
    );
    try context.session.?.setRunBudget(which, capped);
    job.speed = factor;
    job.budget = capped;
}

pub fn setRunBudget(context: *Context, args: proto.RunBudget) Ack {
    context.session.?.setRunBudget(core(args.core), args.instructions) catch |err| return refuse(proto.Ack, err);
    return ack;
}

pub fn readRegister(context: *Context, args: proto.ReadRegister) rpc.Outcome(proto.U32) {
    const which = register(args.register) orelse return .{ .err = .bad_args };
    const value = context.session.?.register(core(args.core), which) catch |err| return refuse(proto.U32, err);
    return .{ .ok = .{ .value = value } };
}

pub fn writeRegister(context: *Context, args: proto.WriteRegister) Ack {
    const which = register(args.register) orelse return .{ .err = .bad_args };
    context.session.?.setRegister(core(args.core), which, args.value) catch |err| return refuse(proto.Ack, err);
    return ack;
}

pub fn readMemory(context: *Context, args: proto.ReadMemory) rpc.Outcome(proto.Memory) {
    if (args.length > context.scratch.len) return .{ .err = code(app_codes.too_long) };
    const into = context.scratch[0..args.length];
    context.session.?.read(core(args.core), args.address, into) catch |err| return refuse(proto.Memory, err);
    return .{ .ok = .{ .bytes = into } };
}

pub fn writeMemory(context: *Context, args: proto.WriteMemory) Ack {
    context.session.?.write(core(args.core), args.address, args.bytes) catch |err| return refuse(proto.Ack, err);
    return ack;
}

pub fn setBreakpoint(context: *Context, args: proto.Point) rpc.Outcome(proto.U32) {
    const id = context.session.?.setBreakpoint(core(args.core), .{ .address = args.address }) catch |err|
        return refuse(proto.U32, err);
    return .{ .ok = .{ .value = id } };
}

pub fn clearBreakpoint(context: *Context, args: proto.PointId) Ack {
    context.session.?.clearBreakpoint(core(args.core), args.id) catch |err| {
        if (err != error.NoSuchBreak) return refuse(proto.Ack, err);
        if (context.modules) |table| if (table.remove(args.id)) return ack;
        return refuse(proto.Ack, err);
    };
    return ack;
}

/// `break NAME` resolves modules before the image, waiting if unknown.
pub fn setBreakpointNamed(context: *Context, args: proto.NamedBreak) rpc.Outcome(proto.NamedPoint) {
    const which = core(args.core);
    if (cores.absent(context.session.?, which)) return .{ .err = code(app_codes.no_core) };
    if (context.modules) |table| if (table.addressOf(args.name)) |address| {
        return placeNamed(context, which, address);
    };
    if (imageOf(context, which)) |image| if (session_symbols.addressOf(image, args.name)) |address| {
        return placeNamed(context, which, address);
    };
    const table = context.modules orelse return refuse(proto.NamedPoint, error.UnknownSymbol);
    const id = table.deferBreak(which, args.name) catch return refuse(proto.NamedPoint, error.NoRoom);
    return .{ .ok = .{ .id = id, .address = 0, .deferred = 1 } };
}

fn placeNamed(context: *Context, which: api.Core, address: u32) rpc.Outcome(proto.NamedPoint) {
    const id = context.session.?.setBreakpoint(which, .{ .address = address }) catch |err|
        return refuse(proto.NamedPoint, err);
    return .{ .ok = .{ .id = id, .address = address, .deferred = 0 } };
}

pub fn imageOf(context: *Context, which: api.Core) ?session_symbols.Image {
    const mapping = context.mapping orelse return null;
    const imageFn = mapping.imageFn orelse return null;
    return imageFn(mapping.context, @backingInt(which));
}

pub fn setWatchpoint(context: *Context, args: proto.Watch) rpc.Outcome(proto.U32) {
    if (args.last < args.first) return .{ .err = .bad_args };
    const kind = std.meta.stringToEnum(@FieldType(session_lib.watch.table.Watch, "kind"), @tagName(args.access)) orelse
        return .{ .err = .bad_args };
    const id = context.session.?.setWatchpoint(
        core(args.core),
        .{ .first = args.first, .last = args.last, .kind = kind },
    ) catch |err|
        return refuse(proto.U32, err);
    return .{ .ok = .{ .value = id } };
}

pub fn clearWatchpoint(context: *Context, args: proto.PointId) Ack {
    context.session.?.clearWatchpoint(core(args.core), args.id) catch |err| return refuse(proto.Ack, err);
    return ack;
}

/// Replies 0 when the id was a breakpoint and 1 when it was a watchpoint.
pub fn removePoint(context: *Context, args: proto.PointId) rpc.Outcome(proto.U32) {
    const removed = context.session.?.removePoint(core(args.core), args.id) catch |err| return refuse(proto.U32, err);
    return .{ .ok = .{ .value = @backingInt(removed) } };
}

pub const subscribe = subscriptions.subscribe;
pub const unsubscribe = subscriptions.unsubscribe;

pub const forget = @import("connection.zig").forget;

pub fn now(context: *Context, args: proto.Now) rpc.Outcome(proto.U64) {
    _ = args;
    const ns = context.session.?.now() catch |err| return refuse(proto.U64, err);
    return .{ .ok = .{ .value = ns } };
}

pub fn interrupt(context: *Context, args: proto.CoreOnly) rpc.Outcome(proto.Stopped) {
    if (context.transport) |plane| plane.cancel();
    const stop = context.session.?.interrupt(core(args.core)) catch |err| return refuse(proto.Stopped, err);
    return .{ .ok = reported(context.session.?, args.core, .{ .stop = stop }) };
}

pub const stopped = stopped_wire.stopped;
pub const reported = stopped_wire.reported;
