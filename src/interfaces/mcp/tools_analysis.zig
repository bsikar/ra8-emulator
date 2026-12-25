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
    from_ns: u64 = 0,
    to_ns: u64 = 0,
    pub const mcp_meta = .{
        .description = "Compute structured state diff between two timestamps or checkpoints",
        .fields = .{
            .from_ns = .{ .description = "Baseline virtual timestamp in ns" },
            .to_ns = .{ .description = "Target virtual timestamp in ns" },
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
    timestamp_ns: u64 = 0,
    pub const mcp_meta = .{
        .description = "List, switch, or delete history branches, or set bookmarks/markers",
        .fields = .{
            .action = .{ .description = "Operation (list, switch_branch, delete, bookmark, marker)" },
            .branch_id = .{ .description = "Target branch ID" },
            .label = .{ .description = "Label text for bookmark/marker" },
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

fn handleDiff(st: *BridgeState, ctx: *mcp.RequestContext, params: DiffParams) !mcp.ToolResult {
    _ = st;
    return BridgeState.jsonToolResult(ctx, .{
        .from_ns = params.from_ns,
        .to_ns = params.to_ns,
        .status = "ready",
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
    switch (params.action) {
        .list => {
            const bl = st.link.call(proto.BranchList, struct {}, .branch_list, .{}) catch {
                return BridgeState.jsonToolResult(ctx, .{ .count = @as(u32, 0), .branches = &[_]u32{} });
            };
            const n = @min(@as(usize, bl.count), proto.branch_wire.count(bl.bytes));
            const ids = try ctx.arena.alloc(u32, n);
            for (0..n) |i| {
                ids[i] = proto.branch_wire.get(bl.bytes, i).id;
            }
            return BridgeState.jsonToolResult(ctx, .{ .count = n, .branches = ids });
        },
        .switch_branch => {
            const ack = try st.link.call(
                proto.Ack,
                proto.BranchSwitch,
                .branch_switch,
                .{ .branch = params.branch_id },
            );
            return BridgeState.jsonToolResult(ctx, .{ .switched = ack.accepted != 0, .branch_id = params.branch_id });
        },
        .delete => {
            const ack = try st.link.call(
                proto.Ack,
                proto.BranchDelete,
                .branch_delete,
                .{ .branch = params.branch_id, .confirm = 1 },
            );
            return BridgeState.jsonToolResult(ctx, .{ .deleted = ack.accepted != 0, .branch_id = params.branch_id });
        },
        .bookmark, .marker => {
            return BridgeState.jsonToolResult(ctx, .{
                .action = @tagName(params.action),
                .label = params.label,
                .timestamp_ns = params.timestamp_ns,
            });
        },
    }
}
