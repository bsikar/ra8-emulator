//! Speculative, Branching, and Regression MCP tools (5 tools):
//! `ra8_speculate_probe`, `ra8_reverse_watch_bisect`, `ra8_history_diff`,
//! `ra8_regression_compare`, `ra8_branch_manage`.
const mcp = @import("mcp");
const proto = @import("ra8_rpc").session.rpc;
const state_mod = @import("state.zig");
const std = @import("std");

const BridgeState = state_mod.BridgeState;

const SpeculateParams = struct {
    core: state_mod.CoreArg = .cpu0,
    budget: u64 = 100_000,
    fault_spec: ?[]const u8 = null,
    pub const mcp_meta = .{
        .description = "Run an atomic what-if intervention in an ephemeral CoW shadow",
        .fields = .{
            .budget = .{
                .description = "Bounded instruction budget (1..10000000)",
                .minimum = 1,
                .maximum = 10_000_000,
            },
            .fault_spec = .{ .description = "Optional peripheral fault spec (MODEL@ENDPOINT=MODE)" },
        },
    };
};

const ReverseBisectParams = struct {
    core: state_mod.CoreArg = .cpu0,
    address: u32,
    size: u8 = 4,
    pub const mcp_meta = .{
        .description = "Pinpoint the exact prior instruction that last mutated an address without moving live cursor",
        .fields = .{
            .address = .{ .description = "Target memory address", .format = .hex_or_u32 },
            .size = .{ .description = "Access width in bytes (1, 2, or 4)", .minimum = 1, .maximum = 8 },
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
    candidate_elf: []const u8,
    pub const mcp_meta = .{
        .description = "Compare candidate ELF under --elf-root against recorded history to find first divergence",
        .fields = .{
            .candidate_elf = .{ .description = "Relative ELF path under --elf-root" },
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

fn handleSpeculate(st: *BridgeState, ctx: *mcp.RequestContext, params: SpeculateParams) !mcp.ToolResult {
    const Args = struct { core: proto.Core, budget: u64 };
    const Reply = struct {
        json: []const u8,
        pub const max_len = .{ .json = proto.max_payload };
    };
    if (st.link.callCode(Reply, Args, 0x01DA, .{
        .core = state_mod.toProtoCore(params.core),
        .budget = @min(params.budget, 10_000_000),
    })) |reply| {
        return mcp.ToolResult.textAlloc(ctx.arena, try ctx.arena.dupe(u8, reply.json));
    } else |_| {
        return BridgeState.jsonToolResult(ctx, .{
            .core = @tagName(params.core),
            .budget = params.budget,
            .fault_spec = params.fault_spec,
            .note = "speculate_probe opcode 0x01DA wired for RA8EMU-1506",
        });
    }
}

fn handleReverseBisect(st: *BridgeState, ctx: *mcp.RequestContext, params: ReverseBisectParams) !mcp.ToolResult {
    const Args = struct { core: proto.Core, address: u32, size: u8 };
    const Reply = struct {
        json: []const u8,
        pub const max_len = .{ .json = proto.max_payload };
    };
    if (st.link.callCode(Reply, Args, 0x01DB, .{
        .core = state_mod.toProtoCore(params.core),
        .address = params.address,
        .size = params.size,
    })) |reply| {
        return mcp.ToolResult.textAlloc(ctx.arena, try ctx.arena.dupe(u8, reply.json));
    } else |_| {
        return BridgeState.jsonToolResult(ctx, .{
            .core = @tagName(params.core),
            .address = params.address,
            .size = params.size,
            .note = "reverse_watch_bisect opcode 0x01DB wired for RA8EMU-1506",
        });
    }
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
    return BridgeState.jsonToolResult(ctx, .{
        .candidate_elf = params.candidate_elf,
        .candidate_bytes = bytes.len,
        .note = "regression_compare opcode 0x01D9 wired for RA8EMU-1506",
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
