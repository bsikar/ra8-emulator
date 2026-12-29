//! Canonical extension helpers for `tools_inspect.zig`:
//! decompilation (`0x01D3`), DWARF locals (`.locals`/`.locals_at`),
//! RTOS snapshot (`0x01D4`), symbols query (`0x01D6`), and dual-core sync (`0x01DC`).
const mcp = @import("mcp");
const ra8_rpc = @import("ra8_rpc");
const state_mod = @import("state.zig");
const std = @import("std");

const BridgeState = state_mod.BridgeState;
const ext_wire = ra8_rpc.session.ext_wire;
const ext_wire_a = ra8_rpc.session.ext_wire_analysis;
const locals_wire = ra8_rpc.locals_wire;
const proto = ra8_rpc.session.rpc;

pub const LocalOut = struct {
    name: []const u8,
    type_name: []const u8,
    size: u32,
    where_kind: u8,
    where_a: u64,
    where_b: u64,
};

pub fn fetchLocals(
    st: *BridgeState,
    arena: std.mem.Allocator,
    core: proto.Core,
    frame: ?u32,
) ![]LocalOut {
    const idx = frame orelse 0;
    const reply = if (idx == 0)
        st.link.call(proto.Locals, proto.CoreOnly, .locals, .{ .core = core }) catch return &.{}
    else
        st.link.call(proto.Locals, proto.CoreFrame, .locals_at, .{ .core = core, .frame = idx }) catch return &.{};
    const rows_copy = try arena.dupe(u8, reply.rows);
    var out: std.ArrayList(LocalOut) = .empty;
    var reader: locals_wire.Reader = .{ .rest = rows_copy };
    while (reader.next() catch null) |row| {
        try out.append(arena, .{
            .name = try arena.dupe(u8, row.name),
            .type_name = try arena.dupe(u8, row.type_name),
            .size = row.size,
            .where_kind = row.where_kind,
            .where_a = row.where_a,
            .where_b = row.where_b,
        });
    }
    return out.items;
}

pub fn handleDecomp(
    st: *BridgeState,
    ctx: *mcp.RequestContext,
    core_arg: state_mod.CoreArg,
    address: ?u32,
    count: u16,
    symbol: []const u8,
) !mcp.ToolResult {
    const core = state_mod.toProtoCore(core_arg);
    const reply = st.link.call(ext_wire.DecompFunctionReply, ext_wire.DecompFunctionAsk, .decomp_function, .{
        .core = core,
        .address = address orelse 0,
        .use_pc = if (address == null and symbol.len == 0) 1 else 0,
        .max_lines = @min(count, 512),
        .symbol = symbol,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "decomp_function RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(core_arg),
        .mode = "decomp",
        .entry = reply.entry,
        .block_count = reply.block_count,
        .line_count = reply.line_count,
        .truncated = reply.truncated != 0,
        .name = try ctx.arena.dupe(u8, reply.name),
        .signature = try ctx.arena.dupe(u8, reply.signature),
        .text = try ctx.arena.dupe(u8, reply.text),
    });
}

pub fn handleRtosSnapshot(
    st: *BridgeState,
    ctx: *mcp.RequestContext,
    core_arg: state_mod.CoreArg,
) !mcp.ToolResult {
    const reply = st.link.call(ext_wire.RtosSnapshotReply, ext_wire.RtosSnapshotAsk, .rtos_snapshot, .{
        .core = state_mod.toProtoCore(core_arg),
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "rtos_snapshot RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(core_arg),
        .kind = "rtos_snapshot",
        .rtos_detected = reply.rtos_detected != 0,
        .current_thread = reply.current_thread,
        .thread_count = reply.thread_count,
        .module_count = reply.module_count,
        .payload = try ctx.arena.dupe(u8, reply.payload),
    });
}

pub fn handleDualCoreSync(st: *BridgeState, ctx: *mcp.RequestContext) !mcp.ToolResult {
    const reply = st.link.call(
        ext_wire_a.DualCoreSyncReply,
        ext_wire_a.DualCoreSyncAsk,
        .dual_core_sync_status,
        .{},
    ) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "dual_core_sync_status RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .kind = "dual_core_sync_status",
        .has_cpu1 = reply.has_cpu1 != 0,
        .cpu0_pc = reply.cpu0_pc,
        .cpu1_pc = reply.cpu1_pc,
        .cpu0_waiting = reply.cpu0_waiting != 0,
        .cpu1_waiting = reply.cpu1_waiting != 0,
        .cpu1_held = reply.cpu1_held != 0,
        .cpu0_retired = reply.cpu0_retired,
        .cpu1_retired = reply.cpu1_retired,
        .ipc_pending_0to1 = reply.ipc_pending_0to1,
        .ipc_pending_1to0 = reply.ipc_pending_1to0,
        .shared_sram_pages = reply.shared_sram_pages,
        .detail = try ctx.arena.dupe(u8, reply.detail),
    });
}

pub fn handleSymbolsQuery(
    st: *BridgeState,
    ctx: *mcp.RequestContext,
    core_arg: state_mod.CoreArg,
    query: []const u8,
) !mcp.ToolResult {
    const reply = st.link.call(ext_wire.SymbolsQueryReply, ext_wire.SymbolsQueryAsk, .symbols_query, .{
        .core = state_mod.toProtoCore(core_arg),
        .query = query,
        .max_results = 64,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "symbols_query RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    const entries_copy = try ctx.arena.dupe(u8, reply.entries);
    const SymOut = struct { address: u32, size: u32, kind: u8, name: []const u8 };
    var syms: std.ArrayList(SymOut) = .empty;
    var view: ext_wire.SymbolsView = .{ .bytes = entries_copy };
    while (view.next()) |row| {
        try syms.append(ctx.arena, .{
            .address = row.address,
            .size = row.size,
            .kind = row.kind,
            .name = row.name,
        });
    }
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(core_arg),
        .kind = "symbols_query",
        .query = query,
        .total_matched = reply.total_matched,
        .returned = reply.returned,
        .symbols = syms.items,
    });
}
