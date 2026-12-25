//! Pull `ra8://` MCP resources and RFC 6570 URI templates (RFC 0001 section 5.2).
const mcp = @import("mcp");
const ra8_rpc = @import("ra8_rpc");
const state_mod = @import("state.zig");
const std = @import("std");
const tools_lab = @import("tools_lab.zig");

const BridgeState = state_mod.BridgeState;
const coverage = ra8_rpc.session.coverage_handlers;
const lab = ra8_rpc.session.lab_handlers;
const lifecycle = ra8_rpc.session.lifecycle;
const proto = ra8_rpc.session.rpc;

pub fn register(router: *mcp.Router, st: *BridgeState) !void {
    try router.addResource(.{
        .uri = "ra8://session/status",
        .name = "Session Status",
        .description = "Loaded machine, virtual clock, and sandbox posture",
        .mimeType = "application/json",
    }, st, readSessionStatus);
    try router.addResource(.{
        .uri = "ra8://session/timeline",
        .name = "Session Timeline",
        .description = "Branch DAG and recorded virtual-time summary",
        .mimeType = "application/json",
    }, st, readTimeline);
    try router.addResource(.{
        .uri = "ra8://rtos/snapshot",
        .name = "RTOS Snapshot",
        .description = "ThreadX threads and TXM module status",
        .mimeType = "application/json",
    }, st, readRtosSnapshot);
    try router.addResource(.{
        .uri = "ra8://display/frame.png",
        .name = "Display Frame",
        .description = "Live LCD/e-ink framebuffer encoded in RAM as PNG",
        .mimeType = "image/png",
    }, st, readDisplayPng);
    try router.addResource(.{
        .uri = "ra8://lab/logic",
        .name = "Virtual Lab Logic",
        .description = "Pin and bus transitions from LogicRecorder",
        .mimeType = "application/json",
    }, st, readLabLogic);
    try router.addResource(.{
        .uri = "ra8://analysis/coverage",
        .name = "Code Coverage",
        .description = "Basic-block and branch coverage snapshot",
        .mimeType = "application/json",
    }, st, readCoverage);

    try registerTemplates(router, st);
}

fn registerTemplates(router: *mcp.Router, st: *BridgeState) !void {
    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://core/{core}/registers",
        .name = "Core Registers",
        .mimeType = "application/json",
    }, st, readCoreRegisters);
    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://core/{core}/fault",
        .name = "Core Fault Report",
        .mimeType = "application/json",
    }, st, readCoreFault);
    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://core/{core}/backtrace",
        .name = "Core Backtrace",
        .mimeType = "application/json",
    }, st, readCoreBacktrace);
    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://core/{core}/memmap",
        .name = "Core Memory Map",
        .mimeType = "application/json",
    }, st, readCoreMemmap);
    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://core/{core}/periph/{block}",
        .name = "Peripheral Block",
        .mimeType = "application/json",
    }, st, readCorePeriph);
    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://core/{core}/decomp/{target}",
        .name = "Function Decompilation",
        .mimeType = "application/json",
    }, st, readCoreDecomp);
    try router.addResourceTemplate(.{
        .uriTemplate = "ra8://console/uart/{channel}",
        .name = "UART Console Ring",
        .mimeType = "text/plain",
    }, st, readUartConsole);
}

fn textContents(
    arena: std.mem.Allocator,
    uri: []const u8,
    mime: []const u8,
    text: []const u8,
) ![]const mcp.ResourceContents {
    const out = try arena.alloc(mcp.ResourceContents, 1);
    out[0] = .{ .text = .{ .uri = uri, .mimeType = mime, .text = text } };
    return out;
}

fn readSessionStatus(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const status = try st.link.call(lifecycle.Status, struct {}, .session_status, .{});
    const text = try mcp.jsonrpc.stringifyAlloc(ctx.arena, .{
        .loaded = status.loaded != 0,
        .machine = try ctx.arena.dupe(u8, status.machine),
        .mode = @tagName(st.link.mode),
        .zero_host_hooks = st.link.hasZeroHostHooks(),
    });
    return textContents(ctx.arena, uri, "application/json", text);
}

fn readTimeline(raw: ?*anyopaque, ctx: *mcp.RequestContext, uri: []const u8) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const now_ns: u64 = if (st.link.call(proto.U64, proto.Now, .now, .{ .core = .cpu0 })) |t| t.value else |_| 0;
    const text = try mcp.jsonrpc.stringifyAlloc(ctx.arena, .{ .now_ns = now_ns });
    return textContents(ctx.arena, uri, "application/json", text);
}

fn readRtosSnapshot(_: ?*anyopaque, ctx: *mcp.RequestContext, uri: []const u8) anyerror![]const mcp.ResourceContents {
    return textContents(ctx.arena, uri, "application/json", "{\"threads\":[],\"modules\":[]}");
}

fn readDisplayPng(raw: ?*anyopaque, ctx: *mcp.RequestContext, uri: []const u8) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const b64 = try tools_lab.encodePngBase64(st, ctx.arena);
    const out = try ctx.arena.alloc(mcp.ResourceContents, 1);
    out[0] = .{ .blob = .{ .uri = uri, .mimeType = "image/png", .blob = b64 } };
    return out;
}

fn readLabLogic(raw: ?*anyopaque, ctx: *mcp.RequestContext, uri: []const u8) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const reply = st.link.call(lab.LogicSnapshotReply, lab.LogicSnapshotArgs, .lab_logic_snapshot, .{
        .since_ns = 0,
        .until_ns = 0xFFFF_FFFF_FFFF_FFFF,
        .max_events = 256,
        .format = .json,
    }) catch return textContents(ctx.arena, uri, "application/json", "{\"events\":[]}");
    return textContents(ctx.arena, uri, "application/json", try ctx.arena.dupe(u8, reply.data));
}

fn readCoverage(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const reply = st.link.call(
        coverage.SnapshotReply,
        proto.CoreOnly,
        .coverage_snapshot,
        .{ .core = .cpu0 },
    ) catch return textContents(ctx.arena, uri, "application/json", "{\"active\":false}");
    return textContents(ctx.arena, uri, "application/json", try ctx.arena.dupe(u8, reply.json));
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

fn readCoreRegisters(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    params: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const cname = mcp.protocol.getTemplateParam(params, "core") orelse return error.InvalidParams;
    const core = state_mod.parseCoreName(cname) orelse return error.InvalidParams;
    const text = try mcp.jsonrpc.stringifyAlloc(ctx.arena, .{
        .core = cname,
        .pc = readReg(st, core, .pc),
        .sp = readReg(st, core, .sp),
        .lr = readReg(st, core, .lr),
        .xpsr = readReg(st, core, .xpsr),
        .r0 = readReg(st, core, .r0),
        .r1 = readReg(st, core, .r1),
        .r2 = readReg(st, core, .r2),
        .r3 = readReg(st, core, .r3),
    });
    return textContents(ctx.arena, uri, "application/json", text);
}

fn readCoreFault(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    params: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const cname = mcp.protocol.getTemplateParam(params, "core") orelse return error.InvalidParams;
    const core = state_mod.parseCoreName(cname) orelse return error.InvalidParams;
    const text = try mcp.jsonrpc.stringifyAlloc(ctx.arena, .{
        .core = cname,
        .pc = readReg(st, core, .pc),
        .xpsr = readReg(st, core, .xpsr),
    });
    return textContents(ctx.arena, uri, "application/json", text);
}

fn readCoreBacktrace(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    params: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const cname = mcp.protocol.getTemplateParam(params, "core") orelse return error.InvalidParams;
    const core = state_mod.parseCoreName(cname) orelse return error.InvalidParams;
    const bt = try st.link.call(proto.Backtrace, proto.CoreOnly, .backtrace, .{ .core = core });
    const text = try mcp.jsonrpc.stringifyAlloc(ctx.arena, .{ .core = cname, .frame_count = bt.count });
    return textContents(ctx.arena, uri, "application/json", text);
}

fn readCoreMemmap(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    params: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const cname = mcp.protocol.getTemplateParam(params, "core") orelse return error.InvalidParams;
    const core = state_mod.parseCoreName(cname) orelse return error.InvalidParams;
    const m = try st.link.call(proto.MapText, proto.MapAsk, .map, .{ .core = core, .json = 1 });
    return textContents(ctx.arena, uri, "application/json", try ctx.arena.dupe(u8, m.text));
}

fn readCorePeriph(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    params: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    const cname = mcp.protocol.getTemplateParam(params, "core") orelse return error.InvalidParams;
    const block = mcp.protocol.getTemplateParam(params, "block") orelse return error.InvalidParams;
    const core = state_mod.parseCoreName(cname) orelse return error.InvalidParams;
    const p = try st.link.call(
        proto.PeriphText,
        proto.PeriphAsk,
        .periph,
        .{ .core = core, .json = 1, .block = block },
    );
    return textContents(ctx.arena, uri, "application/json", try ctx.arena.dupe(u8, p.text));
}

fn readCoreDecomp(
    _: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    params: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const cname = mcp.protocol.getTemplateParam(params, "core") orelse return error.InvalidParams;
    const target = mcp.protocol.getTemplateParam(params, "target") orelse return error.InvalidParams;
    const text = try mcp.jsonrpc.stringifyAlloc(ctx.arena, .{ .core = cname, .target = target });
    return textContents(ctx.arena, uri, "application/json", text);
}

fn readUartConsole(
    raw: ?*anyopaque,
    ctx: *mcp.RequestContext,
    uri: []const u8,
    _: []const mcp.protocol.UriTemplateParam,
) anyerror![]const mcp.ResourceContents {
    const st: *BridgeState = @ptrCast(@alignCast(raw.?));
    return textContents(ctx.arena, uri, "text/plain", try ctx.arena.dupe(u8, st.link.uart_ring.items));
}
