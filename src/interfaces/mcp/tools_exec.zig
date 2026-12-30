//! Execution, Time-Travel, and Breakpoint/Watchpoint MCP tools (8 tools):
//! `ra8_run`, `ra8_pause`, `ra8_step_back`, `ra8_seek`, `ra8_rcont`,
//! `ra8_points_list`, `ra8_breakpoint_manage`, `ra8_watchpoint_manage`.
const mcp = @import("mcp");
const ra8_rpc = @import("ra8_rpc");
const state_mod = @import("state.zig");
const std = @import("std");

const BridgeState = state_mod.BridgeState;
const ext_wire = ra8_rpc.session.ext_wire;
const proto = ra8_rpc.session.rpc;

const max_run_budget: u64 = 10_000_000;
const slice_budget: u64 = 250_000;
pub const max_advance_ns: u64 = 100_000_000;
pub const slice_advance_ns: u64 = 5_000_000;

const RunAction = enum { run, cont, step, next, finish, advance };
const RunParams = struct {
    core: state_mod.CoreArg = .cpu0,
    mode: RunAction = .run,
    budget: u64 = 100_000,
    advance_ns: ?u64 = null,
    pub const mcp_meta = .{
        .description = "Execute bounded CPU instructions or virtual time; budget=0 is rejected",
        .fields = .{
            .core = .{ .description = "Target core (cpu0 or cpu1)" },
            .mode = .{ .description = "Execution mode (run, cont, step, next, finish, advance)" },
            .budget = .{
                .description = "Mandatory finite instruction budget (1..10000000)",
                .minimum = 1,
                .maximum = 10_000_000,
            },
            .advance_ns = .{
                .description = "Virtual nanoseconds to advance when mode=advance (1..100000000)",
                .minimum = 1,
                .maximum = max_advance_ns,
            },
        },
    };
};

const CoreParams = struct {
    core: state_mod.CoreArg = .cpu0,
    pub const mcp_meta = .{
        .description = "Target core selector",
        .fields = .{ .core = .{ .description = "Target core (cpu0 or cpu1)" } },
    };
};

const SeekParams = struct {
    target: []const u8,
    pub const mcp_meta = .{
        .description = "Seek timeline cursor to a target expression (e.g. timestamp, bookmark, or event)",
        .fields = .{ .target = .{ .description = "Seek target expression", .min_length = 1, .max_length = 256 } },
    };
};

const BreakpointAction = enum { set, set_name, clear, remove, skip };
const BreakpointParams = struct {
    core: state_mod.CoreArg = .cpu0,
    action: BreakpointAction = .set,
    address: ?u32 = null,
    name: ?[]const u8 = null,
    id: ?u32 = null,
    pub const mcp_meta = .{
        .description = "Set, clear, remove, or skip execution breakpoints",
        .fields = .{
            .core = .{ .description = "Target core" },
            .action = .{ .description = "Operation (set, set_name, clear, remove, skip)" },
            .address = .{ .description = "Code address (u32 or 0x hex)", .format = .hex_or_u32 },
            .name = .{ .description = "Symbol name for set_name" },
            .id = .{ .description = "Breakpoint ID for remove" },
        },
    };
};

const WatchAction = enum { set, clear };
const WatchAccess = enum { read, write, access };
const WatchpointParams = struct {
    core: state_mod.CoreArg = .cpu0,
    action: WatchAction = .set,
    first: u32,
    last: u32,
    access: WatchAccess = .write,
    pub const mcp_meta = .{
        .description = "Set or clear a memory watchpoint range",
        .fields = .{
            .first = .{ .description = "Range start address", .format = .hex_or_u32 },
            .last = .{ .description = "Range end address", .format = .hex_or_u32 },
            .access = .{ .description = "Access type (read, write, access)" },
        },
    };
};

pub fn register(router: *mcp.Router, st: *BridgeState) !void {
    try router.addToolWithContext(BridgeState, RunParams, void, .{
        .name = "ra8_run",
        .description = "Run/cont/step/next/finish/advance with mandatory finite budget, progress, and cancellation",
        .annotations = .{ .readOnlyHint = false, .openWorldHint = false },
    }, st, handleRun);
    try router.addToolWithContext(BridgeState, CoreParams, void, .{
        .name = "ra8_pause",
        .description = "Pause execution on target core",
        .annotations = .{ .readOnlyHint = false, .idempotentHint = true, .openWorldHint = false },
    }, st, handlePause);
    try router.addToolWithContext(BridgeState, CoreParams, void, .{
        .name = "ra8_step_back",
        .description = "Step one instruction backward in recorded history",
        .annotations = .{ .readOnlyHint = false, .openWorldHint = false },
    }, st, handleStepBack);
    try router.addToolWithContext(BridgeState, SeekParams, void, .{
        .name = "ra8_seek",
        .description = "Seek timeline cursor to a target expression",
        .annotations = .{ .readOnlyHint = false, .openWorldHint = false },
    }, st, handleSeek);
    try router.addToolWithContext(BridgeState, CoreParams, void, .{
        .name = "ra8_rcont",
        .description = "Reverse-continue to previous breakpoint/watchpoint",
        .annotations = .{ .readOnlyHint = false, .openWorldHint = false },
    }, st, handleRcont);
    try router.addToolWithContext(BridgeState, CoreParams, void, .{
        .name = "ra8_points_list",
        .description = "List active and deferred breakpoints and watchpoints",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handlePointsList);
    try router.addToolWithContext(BridgeState, BreakpointParams, void, .{
        .name = "ra8_breakpoint_manage",
        .description = "Manage address or symbol breakpoints",
        .annotations = .{ .readOnlyHint = false, .openWorldHint = false },
    }, st, handleBreakpoint);
    try router.addToolWithContext(BridgeState, WatchpointParams, void, .{
        .name = "ra8_watchpoint_manage",
        .description = "Manage memory watchpoints",
        .annotations = .{ .readOnlyHint = false, .openWorldHint = false },
    }, st, handleWatchpoint);
}

fn toRpcRunMode(mode: RunAction) proto.RunMode {
    return switch (mode) {
        .run => .run,
        .cont => .cont,
        .step => .step,
        .next => .next,
        .finish => .finish,
        .advance => unreachable,
    };
}

fn handleAdvance(
    st: *BridgeState,
    ctx: *mcp.RequestContext,
    core_arg: state_mod.CoreArg,
    ns: u64,
) !mcp.ToolResult {
    if (ns == 0 or ns > max_advance_ns) {
        return mcp.ToolResult.errTextAlloc(
            ctx.arena,
            "advance_ns out of range; supply a finite duration in 1..100000000 ns",
        );
    }
    const core = state_mod.toProtoCore(core_arg);
    try ctx.reportProgress(0, @floatFromInt(ns), "advancing virtual time");

    var advanced: u64 = 0;
    var first_from: ?u64 = null;
    var last: proto.Advanced = .{ .core = core, .from_ns = 0, .to_ns = 0, .reason = .count, .address = 0 };
    while (advanced < ns) {
        if (ctx.isCancelled()) {
            _ = st.link.call(proto.Ack, proto.CoreOnly, .interrupt, .{ .core = core }) catch null;
            return error.Cancelled;
        }
        const step_ns = @min(slice_advance_ns, ns - advanced);
        last = try st.link.call(proto.Advanced, proto.Advance, .advance, .{ .core = core, .ns = step_ns });
        if (first_from == null) first_from = last.from_ns;
        advanced += step_ns;
        try ctx.reportProgress(@floatFromInt(advanced), @floatFromInt(ns), "advancing virtual time");
        if (last.reason != .count or last.to_ns <= last.from_ns) break;
    }

    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(core_arg),
        .from_ns = first_from orelse last.from_ns,
        .to_ns = last.to_ns,
        .reason = @tagName(last.reason),
        .address = last.address,
    });
}

fn readPc(st: *BridgeState, core: proto.Core) u32 {
    const r = st.link.call(
        proto.U32,
        proto.ReadRegister,
        .read_register,
        .{ .core = core, .register = .pc },
    ) catch return 0;
    return r.value;
}

fn handleRun(st: *BridgeState, ctx: *mcp.RequestContext, params: RunParams) !mcp.ToolResult {
    if (params.budget == 0) {
        return mcp.ToolResult.errTextAlloc(
            ctx.arena,
            "Unbounded budget=0 is rejected; supply a finite budget (1..10000000)",
        );
    }
    if (params.mode == .advance) {
        const ns = params.advance_ns orelse return error.InvalidParams;
        return handleAdvance(st, ctx, params.core, ns);
    }

    const capped = @min(params.budget, max_run_budget);
    const core = state_mod.toProtoCore(params.core);
    const rpc_mode = toRpcRunMode(params.mode);
    const is_single = rpc_mode == .step or rpc_mode == .next or rpc_mode == .finish;

    var executed: u64 = 0;
    while (executed < capped) {
        if (ctx.isCancelled()) {
            const intr = st.link.call(proto.Ack, proto.CoreOnly, .interrupt, .{ .core = core }) catch null;
            _ = intr;
            return error.Cancelled;
        }
        const step_n = if (is_single) capped - executed else @min(slice_budget, capped - executed);
        _ = try st.link.call(proto.Ack, proto.Run, .run, .{ .core = core, .mode = rpc_mode, .budget = step_n });
        executed += step_n;
        try ctx.reportProgress(@floatFromInt(executed), @floatFromInt(capped), "executing");

        const stop = st.link.last_stop orelse break;
        if (stop.reason != .count) break;
    }

    const reason = if (st.link.last_stop) |s| @tagName(s.reason) else "completed";
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .mode = @tagName(params.mode),
        .executed_budget = executed,
        .stop_reason = reason,
        .pc = readPc(st, core),
    });
}

fn handlePause(st: *BridgeState, ctx: *mcp.RequestContext, params: CoreParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const ack = try st.link.call(proto.Ack, proto.CoreOnly, .pause, .{ .core = core });
    return BridgeState.jsonToolResult(ctx, .{ .paused = ack.accepted != 0, .core = @tagName(params.core) });
}

fn handleStepBack(st: *BridgeState, ctx: *mcp.RequestContext, params: CoreParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const ack = try st.link.call(proto.Ack, proto.CoreOnly, .step_back, .{ .core = core });
    return BridgeState.jsonToolResult(ctx, .{ .stepped_back = ack.accepted != 0, .core = @tagName(params.core) });
}

fn handleSeek(st: *BridgeState, ctx: *mcp.RequestContext, params: SeekParams) !mcp.ToolResult {
    const ack = try st.link.call(proto.Ack, proto.Seek, .seek, .{ .target = params.target });
    return BridgeState.jsonToolResult(ctx, .{ .accepted = ack.accepted != 0, .target = params.target });
}

fn handleRcont(st: *BridgeState, ctx: *mcp.RequestContext, params: CoreParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const ack = try st.link.call(proto.Ack, proto.CoreOnly, .rcont, .{ .core = core });
    return BridgeState.jsonToolResult(ctx, .{ .accepted = ack.accepted != 0, .core = @tagName(params.core) });
}

fn handlePointsList(st: *BridgeState, ctx: *mcp.RequestContext, params: CoreParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const reply = st.link.call(ext_wire.ListPointsReply, ext_wire.ListPointsAsk, .list_points, .{
        .core = core,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "list_points RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    const entries_copy = try ctx.arena.dupe(u8, reply.entries);
    const PointOut = struct {
        kind: []const u8,
        id: u32,
        address: u32,
        length: u32,
        access: u8,
        enabled: bool,
        hits: u32,
        name: []const u8,
    };
    var points: std.ArrayList(PointOut) = .empty;
    var view: ext_wire.PointsView = .{ .bytes = entries_copy };
    while (view.next()) |row| {
        try points.append(ctx.arena, .{
            .kind = @tagName(row.kind),
            .id = row.id,
            .address = row.address,
            .length = row.length,
            .access = row.access,
            .enabled = row.enabled != 0,
            .hits = row.hits,
            .name = row.name,
        });
    }
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .breakpoint_count = reply.breakpoint_count,
        .watchpoint_count = reply.watchpoint_count,
        .deferred_count = reply.deferred_count,
        .points = points.items,
    });
}

fn handleBreakpoint(st: *BridgeState, ctx: *mcp.RequestContext, params: BreakpointParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    switch (params.action) {
        .set => {
            const addr = params.address orelse return error.InvalidParams;
            const id = try st.link.call(
                proto.PointId,
                proto.Point,
                .set_breakpoint,
                .{ .core = core, .address = addr },
            );
            return BridgeState.jsonToolResult(ctx, .{ .action = "set", .id = id.id, .address = addr });
        },
        .set_name => {
            const name = params.name orelse return error.InvalidParams;
            const np = try st.link.call(
                proto.NamedPoint,
                proto.NamedBreak,
                .set_breakpoint_name,
                .{ .core = core, .name = name },
            );
            return BridgeState.jsonToolResult(ctx, .{
                .action = "set_name",
                .id = np.id,
                .address = np.address,
                .deferred = np.deferred != 0,
            });
        },
        .clear => {
            const addr = params.address orelse return error.InvalidParams;
            const ack = try st.link.call(
                proto.Ack,
                proto.Point,
                .clear_breakpoint,
                .{ .core = core, .address = addr },
            );
            return BridgeState.jsonToolResult(ctx, .{
                .action = "clear",
                .accepted = ack.accepted != 0,
                .address = addr,
            });
        },
        .remove => {
            const id = params.id orelse return error.InvalidParams;
            const ack = try st.link.call(proto.Ack, proto.PointId, .remove_point, .{ .core = core, .id = id });
            return BridgeState.jsonToolResult(ctx, .{ .action = "remove", .accepted = ack.accepted != 0, .id = id });
        },
        .skip => {
            const ack = try st.link.call(proto.Ack, proto.CoreOnly, .skip_bkpt, .{ .core = core });
            return BridgeState.jsonToolResult(ctx, .{ .action = "skip", .accepted = ack.accepted != 0 });
        },
    }
}

fn handleWatchpoint(st: *BridgeState, ctx: *mcp.RequestContext, params: WatchpointParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const acc: proto.Access = switch (params.access) {
        .read => .read,
        .write => .write,
        .access => .access,
    };
    const method: proto.Method = if (params.action == .set) .set_watchpoint else .clear_watchpoint;
    const ack = try st.link.call(proto.Ack, proto.Watch, method, .{
        .core = core,
        .first = params.first,
        .last = params.last,
        .access = acc,
    });
    return BridgeState.jsonToolResult(ctx, .{
        .action = @tagName(params.action),
        .accepted = ack.accepted != 0,
        .first = params.first,
        .last = params.last,
    });
}
