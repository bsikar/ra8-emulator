//! Deep Inspection MCP tools (6 tools):
//! `ra8_inspect_core`, `ra8_read_memory`, `ra8_search_memory`,
//! `ra8_disasm_or_decomp`, `ra8_backtrace_and_locals`, `ra8_inspect_system`.
const mcp = @import("mcp");
const ra8_rpc = @import("ra8_rpc");
const state_mod = @import("state.zig");
const std = @import("std");
const tools_inspect_ext = @import("tools_inspect_ext.zig");

const BridgeState = state_mod.BridgeState;
const backtrace_wire = ra8_rpc.backtrace_wire;
const ext_wire = ra8_rpc.session.ext_wire;
const proto = ra8_rpc.session.rpc;

pub const max_read_memory_bytes: u32 = 64 * 1024;
pub const max_search_memory_bytes: u32 = 4 * 1024 * 1024;
pub const max_disasm_insns: u16 = 256;
pub const max_stack_frames: usize = 64;

const InspectCoreParams = struct {
    core: state_mod.CoreArg = .cpu0,
    pub const mcp_meta = .{
        .description = "Capture core registers, stack report, and source location in one dossier",
        .fields = .{ .core = .{ .description = "Target core (cpu0 or cpu1)" } },
    };
};

const ReadMemoryParams = struct {
    core: state_mod.CoreArg = .cpu0,
    address: u32,
    length: u32 = 64,
    pub const mcp_meta = .{
        .description = "Read bounded guest memory (capped at 64 KiB) as lowercase hex",
        .fields = .{
            .address = .{ .description = "Start address (u32 or 0x hex)", .format = .hex_or_u32 },
            .length = .{ .description = "Byte length (1..65536)", .minimum = 1, .maximum = 65536 },
        },
    };
};

const SearchMemoryParams = struct {
    core: state_mod.CoreArg = .cpu0,
    pattern_hex: []const u8,
    start: u32 = 0x2200_0000,
    length: u32 = 65536,
    max_hits: u32 = 16,
    pub const mcp_meta = .{
        .description = "Search guest memory for a hex byte sequence server-side (up to 4 MiB)",
        .fields = .{
            .pattern_hex = .{ .description = "Hex byte pattern to search (e.g. deadbeef)" },
            .start = .{ .description = "Search base address", .format = .hex_or_u32 },
            .length = .{ .description = "Search window bytes (capped at 4 MiB)" },
        },
    };
};

const DisasmMode = enum { disasm, decomp };
const DisasmParams = struct {
    core: state_mod.CoreArg = .cpu0,
    mode: DisasmMode = .disasm,
    address: ?u32 = null,
    count: u16 = 24,
    symbol: []const u8 = "",
    pub const mcp_meta = .{
        .description = "Disassemble (canonical 0x012F) or decompile (0x01D3) instructions at PC, address, or symbol",
        .fields = .{
            .address = .{ .description = "Optional start address (defaults to current PC)", .format = .hex_or_u32 },
            .count = .{ .description = "Instruction or line count (capped at 256/512)", .minimum = 1, .maximum = 512 },
            .symbol = .{ .description = "Optional symbol name for mode=decomp" },
        },
    };
};

const BacktraceParams = struct {
    core: state_mod.CoreArg = .cpu0,
    frame: ?u32 = null,
    pub const mcp_meta = .{
        .description = "Read unwound call backtrace (capped at 64 frames) and DWARF locals",
        .fields = .{
            .frame = .{ .description = "Optional frame index for locals_at (0 = current frame)" },
        },
    };
};

const SystemKind = enum { periph, memmap, rtos_snapshot, dual_core_sync_status, symbols_query };
const InspectSystemParams = struct {
    core: state_mod.CoreArg = .cpu0,
    kind: SystemKind = .periph,
    block: []const u8 = "",
    query: []const u8 = "",
    pub const mcp_meta = .{
        .description = "Inspect peripherals, memory map, ThreadX/TXM RTOS snapshot, dual-core sync, or symbols",
        .fields = .{
            .kind = .{
                .description = "Inspection kind (periph, memmap, rtos_snapshot, dual_core_sync_status, symbols_query)",
            },
            .block = .{ .description = "Peripheral block name for kind=periph (empty lists all blocks)" },
            .query = .{ .description = "Symbol prefix query for kind=symbols_query" },
        },
    };
};

pub fn register(router: *mcp.Router, st: *BridgeState) !void {
    try router.addToolWithContext(BridgeState, InspectCoreParams, void, .{
        .name = "ra8_inspect_core",
        .description = "Read core registers, stack report, and PC source line",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleInspectCore);
    try router.addToolWithContext(BridgeState, ReadMemoryParams, void, .{
        .name = "ra8_read_memory",
        .description = "Read bounded guest memory (<= 64 KiB)",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleReadMemory);
    try router.addToolWithContext(BridgeState, SearchMemoryParams, void, .{
        .name = "ra8_search_memory",
        .description = "Search guest memory for a hex byte pattern (0x01D7)",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleSearchMemory);
    try router.addToolWithContext(BridgeState, DisasmParams, void, .{
        .name = "ra8_disasm_or_decomp",
        .description = "Annotated disassembly (0x012F) or static decompilation (0x01D3)",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleDisasm);
    try router.addToolWithContext(BridgeState, BacktraceParams, void, .{
        .name = "ra8_backtrace_and_locals",
        .description = "Read stack backtrace and local variables",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleBacktrace);
    try router.addToolWithContext(BridgeState, InspectSystemParams, void, .{
        .name = "ra8_inspect_system",
        .description = "Inspect peripherals, memory map, RTOS snapshot, dual-core sync, or symbols",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleInspectSystem);
}

fn readReg(st: *BridgeState, core: proto.Core, reg: proto.Register) u32 {
    const r = st.link.call(
        proto.U32,
        proto.ReadRegister,
        .read_register,
        .{ .core = core, .register = reg },
    ) catch return 0;
    return r.value;
}

fn handleInspectCore(st: *BridgeState, ctx: *mcp.RequestContext, params: InspectCoreParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const pc = readReg(st, core, .pc);
    const sp = readReg(st, core, .sp);
    const lr = readReg(st, core, .lr);
    const xpsr = readReg(st, core, .xpsr);
    const r0 = readReg(st, core, .r0);
    const r1 = readReg(st, core, .r1);
    const r2 = readReg(st, core, .r2);
    const r3 = readReg(st, core, .r3);
    const primask = readReg(st, core, .primask);
    const control = readReg(st, core, .control);

    const src = st.link.call(proto.SourceLine, proto.CoreOnly, .source_line, .{ .core = core }) catch null;
    const src_path = if (src) |s| (if (s.found != 0) try ctx.arena.dupe(u8, s.path) else "") else "";
    const src_line: u32 = if (src) |s| (if (s.found != 0) s.line else 0) else 0;

    const stack = st.link.call(proto.StackReport, proto.CoreOnly, .stack, .{ .core = core }) catch null;
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .registers = .{
            .r0 = r0,
            .r1 = r1,
            .r2 = r2,
            .r3 = r3,
            .sp = sp,
            .lr = lr,
            .pc = pc,
            .xpsr = xpsr,
            .primask = primask,
            .control = control,
        },
        .source = .{ .path = src_path, .line = src_line },
        .stack = if (stack) |s| .{
            .msp = s.msp,
            .psp = s.psp,
            .low_msp = s.low_msp,
            .overflow = s.overflow,
        } else null,
    });
}

fn handleReadMemory(st: *BridgeState, ctx: *mcp.RequestContext, params: ReadMemoryParams) !mcp.ToolResult {
    if (params.length == 0 or params.length > max_read_memory_bytes) {
        return mcp.ToolResult.errTextAlloc(ctx.arena, "read_memory length must be in 1..65536");
    }
    const mem = try st.link.call(proto.Memory, proto.ReadMemory, .read_memory, .{
        .core = state_mod.toProtoCore(params.core),
        .address = params.address,
        .length = params.length,
    });
    const hex = try ctx.arena.alloc(u8, mem.bytes.len * 2);
    const digits = "0123456789abcdef";
    for (mem.bytes, 0..) |b, i| {
        hex[i * 2] = digits[b >> 4];
        hex[i * 2 + 1] = digits[b & 0xF];
    }
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .address = params.address,
        .length = mem.bytes.len,
        .hex = hex,
    });
}

fn handleSearchMemory(st: *BridgeState, ctx: *mcp.RequestContext, params: SearchMemoryParams) !mcp.ToolResult {
    if (params.pattern_hex.len == 0 or (params.pattern_hex.len & 1) != 0) return error.InvalidParams;
    const pat_len = params.pattern_hex.len / 2;
    if (pat_len > ext_wire.MemorySearchAsk.max_len.pattern) return error.InvalidParams;
    const needle = try ctx.arena.alloc(u8, pat_len);
    _ = std.fmt.hexToBytes(needle, params.pattern_hex) catch return error.InvalidParams;

    const reply = st.link.call(ext_wire.MemorySearchReply, ext_wire.MemorySearchAsk, .memory_search, .{
        .core = state_mod.toProtoCore(params.core),
        .start = params.start,
        .length = @min(params.length, max_search_memory_bytes),
        .pattern = needle,
        .max_hits = @intCast(@min(@max(params.max_hits, 1), 256)),
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "memory_search RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    const hits_copy = try ctx.arena.dupe(u8, reply.hits);
    var hits: std.ArrayList(u32) = .empty;
    var view: ext_wire.MemoryHitsView = .{ .bytes = hits_copy };
    while (view.next()) |addr| {
        try hits.append(ctx.arena, addr);
    }
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .scanned_bytes = reply.scanned_bytes,
        .hit_count = reply.hit_count,
        .truncated = reply.truncated != 0,
        .matches = hits.items,
    });
}

fn handleDisasm(st: *BridgeState, ctx: *mcp.RequestContext, params: DisasmParams) !mcp.ToolResult {
    if (params.mode == .decomp) {
        return tools_inspect_ext.handleDecomp(st, ctx, params.core, params.address, params.count, params.symbol);
    }
    const core = state_mod.toProtoCore(params.core);
    const count: u8 = @intCast(@min(params.count, @as(u16, @intCast(proto.disasm_max_rows))));
    const reply = try st.link.call(proto.DisasmReply, proto.DisasmAsk, .disasm, .{
        .core = core,
        .address = params.address orelse 0,
        .count = count,
        .use_pc = if (params.address == null) 1 else 0,
    });
    const rows_copy = try ctx.arena.dupe(u8, reply.rows);
    const RowOut = struct { address: u32, size: u8, text: []const u8, symbol: []const u8 };
    var rows: std.ArrayList(RowOut) = .empty;
    var reader: proto.disasm_wire.Reader = .{ .rest = rows_copy };
    while (reader.next() catch null) |row| {
        if (rows.items.len >= max_disasm_insns) break;
        try rows.append(ctx.arena, .{
            .address = row.address,
            .size = row.size,
            .text = row.text,
            .symbol = row.symbol,
        });
    }
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .mode = @tagName(params.mode),
        .pc = reply.pc,
        .instructions = rows.items,
    });
}

fn handleBacktrace(st: *BridgeState, ctx: *mcp.RequestContext, params: BacktraceParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const bt = try st.link.call(proto.Backtrace, proto.CoreOnly, .backtrace, .{ .core = core });
    const frames_copy = try ctx.arena.dupe(u8, bt.frames);
    const FrameOut = struct { pc: u32, offset: u32, name: []const u8, file: []const u8, line: u32 };
    var frames: std.ArrayList(FrameOut) = .empty;
    var reader: backtrace_wire.Reader = .{ .rest = frames_copy };
    while (reader.next() catch null) |f| {
        if (frames.items.len >= max_stack_frames) break;
        try frames.append(ctx.arena, .{
            .pc = f.pc,
            .offset = f.offset,
            .name = try ctx.arena.dupe(u8, f.name),
            .file = try ctx.arena.dupe(u8, f.file),
            .line = f.line,
        });
    }
    const locals = try tools_inspect_ext.fetchLocals(st, ctx.arena, core, params.frame);
    return BridgeState.jsonToolResult(ctx, .{
        .core = @tagName(params.core),
        .frame = params.frame orelse 0,
        .frame_count = frames.items.len,
        .frames = frames.items,
        .local_count = locals.len,
        .locals = locals,
    });
}

fn handleInspectSystem(st: *BridgeState, ctx: *mcp.RequestContext, params: InspectSystemParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    return switch (params.kind) {
        .periph => blk: {
            const p = try st.link.call(proto.PeriphText, proto.PeriphAsk, .periph, .{
                .core = core,
                .json = 1,
                .block = params.block,
            });
            break :blk mcp.ToolResult.textAlloc(ctx.arena, try ctx.arena.dupe(u8, p.text));
        },
        .memmap => blk: {
            const m = try st.link.call(proto.MapText, proto.MapAsk, .map, .{ .core = core, .json = 1 });
            break :blk mcp.ToolResult.textAlloc(ctx.arena, try ctx.arena.dupe(u8, m.text));
        },
        .rtos_snapshot => tools_inspect_ext.handleRtosSnapshot(st, ctx, params.core),
        .dual_core_sync_status => tools_inspect_ext.handleDualCoreSync(st, ctx),
        .symbols_query => tools_inspect_ext.handleSymbolsQuery(st, ctx, params.core, params.query),
    };
}
