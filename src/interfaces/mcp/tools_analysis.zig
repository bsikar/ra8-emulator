//! Speculative, Branching, and Regression MCP tools (5 tools):
//! `ra8_speculate_probe`, `ra8_reverse_watch_bisect`, `ra8_history_diff`,
//! `ra8_regression_compare`, `ra8_branch_manage`.
const mcp = @import("mcp");
const ra8_rpc = @import("ra8_rpc");
const state_mod = @import("state.zig");
const std = @import("std");

const BridgeState = state_mod.BridgeState;
const ext_wire_a = ra8_rpc.session.ext_wire_analysis;
const proto = ra8_rpc.session.rpc;

const SpeculateParams = struct {
    core: state_mod.CoreArg = .cpu0,
    budget: u64 = 100_000,
    fault_spec: ?[]const u8 = null,
    capture_display: bool = false,
    pub const mcp_meta = .{
        .description = "Run an atomic what-if intervention in an ephemeral CoW shadow",
        .fields = .{
            .budget = .{
                .description = "Bounded instruction budget (1..10000000)",
                .minimum = 1,
                .maximum = 10_000_000,
            },
            .fault_spec = .{ .description = "Optional peripheral fault spec (MODEL@ENDPOINT=MODE)" },
            .capture_display = .{ .description = "Capture shadow display PNG after execution" },
        },
    };
};

const ReverseBisectParams = struct {
    core: state_mod.CoreArg = .cpu0,
    address: u32,
    size: u8 = 4,
    max_steps: u64 = 10_000,
    pub const mcp_meta = .{
        .description = "Pinpoint the exact prior instruction that last mutated an address without moving live cursor",
        .fields = .{
            .address = .{ .description = "Target memory address", .format = .hex_or_u32 },
            .size = .{ .description = "Access width in bytes (1..64)", .minimum = 1, .maximum = 64 },
            .max_steps = .{ .description = "Maximum rewind/replay step budget", .minimum = 1, .maximum = 10_000_000 },
        },
    };
};

const DiffParams = struct {
    a: ?[]const u8 = null,
    b: ?[]const u8 = null,
    from_ns: u64 = 0,
    to_ns: u64 = 0,
    pub const mcp_meta = .{
        .description = "Compute structured state diff between two history checkpoints, bookmarks, or timestamps",
        .fields = .{
            .a = .{ .description = "Baseline checkpoint/bookmark/position spec (default: 'now' or from_ns)" },
            .b = .{ .description = "Target checkpoint/bookmark/position spec (default: 'now' or to_ns)" },
            .from_ns = .{ .description = "Baseline virtual timestamp in ns (used when a is omitted)" },
            .to_ns = .{ .description = "Target virtual timestamp in ns (used when b is omitted)" },
        },
    };
};

const RegressionParams = struct {
    core: state_mod.CoreArg = .cpu0,
    candidate_elf: []const u8,
    budget_steps: u64 = 10_000,
    pub const mcp_meta = .{
        .description = "Compare candidate ELF under --elf-root against recorded history to find first divergence",
        .fields = .{
            .core = .{ .description = "Target core (cpu0 or cpu1)" },
            .candidate_elf = .{ .description = "Relative ELF path under --elf-root" },
            .budget_steps = .{ .description = "Bounded step budget for isolated replay comparison" },
        },
    };
};

const BranchAction = enum { list, switch_branch, delete, bookmark, marker };
const BranchParams = struct {
    action: BranchAction = .list,
    branch_id: u32 = 0,
    label: []const u8 = "",
    place: []const u8 = "",
    timestamp_ns: u64 = 0,
    pub const mcp_meta = .{
        .description = "List, switch, or delete history branches, or set bookmarks/markers",
        .fields = .{
            .action = .{ .description = "Operation (list, switch_branch, delete, bookmark, marker)" },
            .branch_id = .{ .description = "Target branch ID" },
            .label = .{ .description = "Label text for bookmark/marker" },
            .place = .{ .description = "Symbol or 0x address for marker_set" },
        },
    };
};

pub fn register(router: *mcp.Router, st: *BridgeState) !void {
    try router.addToolWithContext(BridgeState, SpeculateParams, void, .{
        .name = "ra8_speculate_probe",
        .description = "Atomic speculative what-if probe inside ephemeral CoW shadow (0x01DA)",
        .annotations = .{ .readOnlyHint = true, .openWorldHint = false },
    }, st, handleSpeculate);
    try router.addToolWithContext(BridgeState, ReverseBisectParams, void, .{
        .name = "ra8_reverse_watch_bisect",
        .description = "Reverse mutation bisect for an address (0x01DB)",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleReverseBisect);
    try router.addToolWithContext(BridgeState, DiffParams, void, .{
        .name = "ra8_history_diff",
        .description = "Diff emulator state across history checkpoints (0x013C)",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleDiff);
    try router.addToolWithContext(BridgeState, RegressionParams, void, .{
        .name = "ra8_regression_compare",
        .description = "Compare candidate ELF against recorded history (0x01D9)",
        .annotations = .{ .readOnlyHint = true, .openWorldHint = false },
    }, st, handleRegression);
    try router.addToolWithContext(BridgeState, BranchParams, void, .{
        .name = "ra8_branch_manage",
        .description = "List/switch/delete history branches and set bookmarks/markers",
        .annotations = .{ .readOnlyHint = false, .openWorldHint = false },
    }, st, handleBranch);
}

fn hexAlloc(arena: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try arena.alloc(u8, bytes.len * 2);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0xF];
    }
    return out;
}

fn base64Alloc(arena: std.mem.Allocator, bytes: []const u8) ![]u8 {
    if (bytes.len == 0) return try arena.alloc(u8, 0);
    const b64 = try arena.alloc(u8, std.base64.standard.Encoder.calcSize(bytes.len));
    _ = std.base64.standard.Encoder.encode(b64, bytes);
    return b64;
}

fn handleSpeculate(st: *BridgeState, ctx: *mcp.RequestContext, params: SpeculateParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    var iv_buf: [1024]u8 = undefined;
    var iv_bytes: []const u8 = "";
    if (params.fault_spec) |spec| {
        if (spec.len > 0) {
            var w: std.Io.Writer = .fixed(&iv_buf);
            ext_wire_a.encodeIntervention(&w, .{ .set_fault = .{ .core = core, .spec = spec } }) catch {
                return mcp.ToolResult.errTextAlloc(ctx.arena, "fault_spec too long for intervention buffer");
            };
            iv_bytes = w.buffered();
        }
    }
    const reply = st.link.call(
        ext_wire_a.SpeculateProbeReply,
        ext_wire_a.SpeculateProbeAsk,
        .speculate_probe,
        .{
            .core = core,
            .budget_steps = @min(@max(params.budget, 1), 10_000_000),
            .capture_display = @intFromBool(params.capture_display),
            .interventions = iv_bytes,
        },
    ) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "speculate_probe RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .stop_reason = @tagName(reply.stop_reason),
        .pc = reply.pc,
        .steps_run = reply.steps_run,
        .virtual_ns_delta = reply.virtual_ns_delta,
        .cfsr = reply.cfsr,
        .hfsr = reply.hfsr,
        .parent_digest = try hexAlloc(ctx.arena, reply.parent_digest),
        .shadow_digest = try hexAlloc(ctx.arena, reply.shadow_digest),
        .state_changed = reply.state_changed != 0,
        .uart_delta = try ctx.arena.dupe(u8, reply.uart_delta),
        .display_png_base64 = try base64Alloc(ctx.arena, reply.display_png),
    });
}

fn handleReverseBisect(st: *BridgeState, ctx: *mcp.RequestContext, params: ReverseBisectParams) !mcp.ToolResult {
    const reply = st.link.call(
        ext_wire_a.ReverseWatchBisectReply,
        ext_wire_a.ReverseWatchBisectAsk,
        .reverse_watch_bisect,
        .{
            .core = state_mod.toProtoCore(params.core),
            .address = params.address,
            .length = params.size,
            .max_steps = @min(@max(params.max_steps, 1), 10_000_000),
        },
    ) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "reverse_watch_bisect RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .address = params.address,
        .size = params.size,
        .found = reply.found != 0,
        .pc = reply.pc,
        .virtual_ns = reply.virtual_ns,
        .old_value = reply.old_value,
        .new_value = reply.new_value,
        .detail = try ctx.arena.dupe(u8, reply.detail),
    });
}

fn formatDiffSide(buf: []u8, explicit: ?[]const u8, ns: u64) ![]const u8 {
    if (explicit) |s| {
        if (s.len > 0) return s;
    }
    if (ns == 0) return "now";
    return std.fmt.bufPrint(buf, "{d}", .{ns});
}

fn handleDiff(st: *BridgeState, ctx: *mcp.RequestContext, params: DiffParams) !mcp.ToolResult {
    var a_buf: [32]u8 = undefined;
    var b_buf: [32]u8 = undefined;
    const side_a = try formatDiffSide(&a_buf, params.a, params.from_ns);
    const side_b = try formatDiffSide(&b_buf, params.b, params.to_ns);

    const wire = st.link.call(proto.DiffWire, proto.DiffArgs, .diff, .{
        .a = side_a,
        .b = side_b,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "history diff RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };

    var decoded = proto.diff_wire.decode(ctx.arena, wire.bytes) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "history diff decode failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    defer decoded.deinit(ctx.arena);

    return BridgeState.jsonToolResult(ctx, .{
        .a = side_a,
        .b = side_b,
        .order = @tagName(decoded.order),
        .frames = decoded.frames,
        .regs_changed = decoded.regs.len,
        .pages_changed = decoded.pages.len,
        .periphs_changed = decoded.periphs.len,
    });
}

fn handleRegression(st: *BridgeState, ctx: *mcp.RequestContext, params: RegressionParams) !mcp.ToolResult {
    const jail = st.elf_jail orelse return mcp.ToolResult.errTextAlloc(ctx.arena, "No --elf-root configured");
    const bytes = jail.readElf(ctx.arena, params.candidate_elf) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "Candidate ELF rejected: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    if (bytes.len > ext_wire_a.max_blob) {
        return mcp.ToolResult.errTextAlloc(ctx.arena, "Candidate ELF exceeds regression_compare payload limit");
    }
    const reply = st.link.call(
        ext_wire_a.RegressionCompareReply,
        ext_wire_a.RegressionCompareAsk,
        .regression_compare,
        .{
            .core = state_mod.toProtoCore(params.core),
            .budget_steps = params.budget_steps,
            .candidate_elf = bytes,
        },
    ) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "regression_compare RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .candidate_elf = params.candidate_elf,
        .candidate_bytes = bytes.len,
        .verdict = @tagName(reply.verdict),
        .diverging_checkpoint = reply.diverging_checkpoint,
        .pc_expected = reply.pc_expected,
        .pc_actual = reply.pc_actual,
        .added_symbols = reply.added_symbols,
        .removed_symbols = reply.removed_symbols,
        .changed_symbols = reply.changed_symbols,
        .detail = try ctx.arena.dupe(u8, reply.detail),
    });
}

fn handleBranch(st: *BridgeState, ctx: *mcp.RequestContext, params: BranchParams) !mcp.ToolResult {
    return switch (params.action) {
        .list => handleBranchList(st, ctx),
        .switch_branch => blk: {
            const ack = try st.link.call(
                proto.Ack,
                proto.BranchSwitch,
                .branch_switch,
                .{ .branch = params.branch_id },
            );
            break :blk BridgeState.jsonToolResult(ctx, .{
                .switched = ack.accepted != 0,
                .branch_id = params.branch_id,
            });
        },
        .delete => blk: {
            const ack = try st.link.call(
                proto.Ack,
                proto.BranchDelete,
                .branch_delete,
                .{ .branch = params.branch_id, .confirm = 1 },
            );
            break :blk BridgeState.jsonToolResult(ctx, .{
                .deleted = ack.accepted != 0,
                .branch_id = params.branch_id,
            });
        },
        .bookmark => handleBookmarkSet(st, ctx, params),
        .marker => handleMarkerSet(st, ctx, params),
    };
}

fn handleBranchList(st: *BridgeState, ctx: *mcp.RequestContext) !mcp.ToolResult {
    const bl = st.link.call(proto.BranchList, struct {}, .branch_list, .{}) catch {
        return BridgeState.jsonToolResult(ctx, .{ .count = @as(u32, 0), .branches = &[_]u32{} });
    };
    const n = @min(@as(usize, bl.count), proto.branch_wire.count(bl.bytes));
    const ids = try ctx.arena.alloc(u32, n);
    for (0..n) |i| {
        ids[i] = proto.branch_wire.get(bl.bytes, i).id;
    }
    return BridgeState.jsonToolResult(ctx, .{ .count = n, .branches = ids });
}

fn handleBookmarkSet(st: *BridgeState, ctx: *mcp.RequestContext, params: BranchParams) !mcp.ToolResult {
    if (params.label.len == 0) {
        return mcp.ToolResult.errTextAlloc(ctx.arena, "bookmark requires a non-empty label");
    }
    const res = st.link.call(proto.NavQueryResult, proto.BookmarkSetArgs, .bookmark_set, .{
        .name = params.label,
        .has_position = if (params.branch_id != 0 or params.timestamp_ns != 0) 1 else 0,
        .branch = params.branch_id,
        .r = params.timestamp_ns,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "bookmark_set RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .action = "bookmark",
        .label = params.label,
        .found = res.found != 0,
        .branch = res.branch,
        .count = res.count,
        .virtual_ns = res.virtual_ns,
    });
}

fn handleMarkerSet(st: *BridgeState, ctx: *mcp.RequestContext, params: BranchParams) !mcp.ToolResult {
    if (params.label.len == 0) {
        return mcp.ToolResult.errTextAlloc(ctx.arena, "marker requires a non-empty label");
    }
    const place = if (params.place.len > 0) params.place else params.label;
    const res = st.link.call(proto.NavQueryResult, proto.MarkerSetArgs, .marker_set, .{
        .name = params.label,
        .place = place,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "marker_set RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .action = "marker",
        .label = params.label,
        .place = place,
        .found = res.found != 0,
        .count = res.count,
        .virtual_ns = res.virtual_ns,
    });
}
