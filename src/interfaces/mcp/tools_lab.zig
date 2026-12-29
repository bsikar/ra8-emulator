//! Virtual Lab, Visual I/O, and State Mutation MCP tools (4 tools):
//! `ra8_capture_display`, `ra8_lab_capture`, `ra8_hardware_mutate`, `ra8_write_state`.
const mcp = @import("mcp");
const ra8_render = @import("ra8_render");
const ra8_rpc = @import("ra8_rpc");
const state_mod = @import("state.zig");
const std = @import("std");

const BridgeState = state_mod.BridgeState;
const coverage = ra8_rpc.session.coverage_handlers;
const ext_wire = ra8_rpc.session.ext_wire;
const lab = ra8_rpc.session.lab_handlers;
const proto = ra8_rpc.session.rpc;

const CaptureDisplayParams = struct {
    fallback_placeholder: bool = true,
    pub const mcp_meta = .{
        .description = "Capture the live LCD/e-ink framebuffer encoded in RAM as a native MCP image/png block",
        .fields = .{
            .fallback_placeholder = .{ .description = "Return a 1x1 PNG when no display panel is active" },
        },
    };
};

const LabCaptureKind = enum { logic, audio, coverage, uart_tail };
const LabCaptureParams = struct {
    core: state_mod.CoreArg = .cpu0,
    kind: LabCaptureKind = .logic,
    since_ns: u64 = 0,
    until_ns: u64 = 0xFFFF_FFFF_FFFF_FFFF,
    since_seq: u64 = 0,
    max_events: u32 = 256,
    pub const mcp_meta = .{
        .description = "Capture virtual lab logic transitions, audio PCM, code coverage, or UART ring tail",
        .fields = .{
            .kind = .{ .description = "Capture kind (logic, audio, coverage, uart_tail)" },
            .since_seq = .{ .description = "Monotonic sequence cursor for audio or uart_tail capture" },
            .max_events = .{
                .description = "Maximum logic transitions or audio samples",
                .minimum = 1,
                .maximum = 4096,
            },
        },
    };
};

const HardwareAction = enum { plug, unplug, set_fault, clear_fault, input_tap, input_button };
const HardwareMutateParams = struct {
    core: state_mod.CoreArg = .cpu0,
    action: HardwareAction,
    spec: []const u8 = "",
    at_ns: u64 = 0,
    x: u16 = 0,
    y: u16 = 0,
    button: u8 = 0,
    pub const mcp_meta = .{
        .description = "Plug/unplug virtual parts, inject/clear peripheral faults, or schedule touch/button input",
        .fields = .{
            .action = .{
                .description = "Mutation action (plug, unplug, set_fault, clear_fault, input_tap, input_button)",
            },
            .spec = .{ .description = "Part/fault spec (e.g. MODEL@ENDPOINT or MODEL@ENDPOINT=MODE)" },
        },
    };
};

const WriteKind = enum { register, memory };
const WriteStateParams = struct {
    core: state_mod.CoreArg = .cpu0,
    kind: WriteKind,
    register: ?[]const u8 = null,
    value: ?u32 = null,
    address: ?u32 = null,
    hex_bytes: ?[]const u8 = null,
    pub const mcp_meta = .{
        .description = "Write a CPU register or bounded guest memory bytes",
        .fields = .{
            .kind = .{ .description = "Target (register or memory)" },
            .address = .{ .description = "Memory write address", .format = .hex_or_u32 },
            .value = .{ .description = "32-bit register value", .format = .hex_or_u32 },
        },
    };
};

pub fn register(router: *mcp.Router, st: *BridgeState) !void {
    try router.addToolWithContext(BridgeState, CaptureDisplayParams, void, .{
        .name = "ra8_capture_display",
        .description = "Capture LCD/e-ink framebuffer as native MCP image/png block",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleCaptureDisplay);
    try router.addToolWithContext(BridgeState, LabCaptureParams, void, .{
        .name = "ra8_lab_capture",
        .description = "Read virtual lab logic, audio, coverage, or UART console ring",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleLabCapture);
    try router.addToolWithContext(BridgeState, HardwareMutateParams, void, .{
        .name = "ra8_hardware_mutate",
        .description = "Plug/unplug parts, inject/clear faults, or schedule touch/button inputs",
        .annotations = .{ .readOnlyHint = false, .destructiveHint = true, .openWorldHint = false },
    }, st, handleHardwareMutate);
    try router.addToolWithContext(BridgeState, WriteStateParams, void, .{
        .name = "ra8_write_state",
        .description = "Write CPU registers or guest memory bytes",
        .annotations = .{ .readOnlyHint = false, .destructiveHint = true, .openWorldHint = false },
    }, st, handleWriteState);
}

fn encodeBase64(arena: std.mem.Allocator, raw: []const u8) ![]u8 {
    const b64_len = std.base64.standard.Encoder.calcSize(raw.len);
    const b64 = try arena.alloc(u8, b64_len);
    _ = std.base64.standard.Encoder.encode(b64, raw);
    return b64;
}

pub fn capturePngBase64(st: *BridgeState, arena: std.mem.Allocator, fallback_placeholder: bool) !?[]u8 {
    const snap_opt = st.link.call(ext_wire.DisplaySnapshotReply, ext_wire.DisplaySnapshotAsk, .display_snapshot, .{
        .format = .png,
    }) catch null;
    if (snap_opt) |snap| {
        if (snap.bytes.len > 0) return try encodeBase64(arena, snap.bytes);
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    if (try st.link.captureFramebufferRgba(arena)) |fb| {
        try ra8_render.png.encode(arena, &out.writer, fb.width, fb.height, fb.rgba);
        return try encodeBase64(arena, out.written());
    }
    if (!fallback_placeholder) return null;
    const blank = [_]u8{ 0, 0, 0, 255 };
    try ra8_render.png.encode(arena, &out.writer, 1, 1, &blank);
    return try encodeBase64(arena, out.written());
}

pub fn encodePngBase64(st: *BridgeState, arena: std.mem.Allocator) ![]u8 {
    return (try capturePngBase64(st, arena, true)).?;
}

fn handleCaptureDisplay(st: *BridgeState, ctx: *mcp.RequestContext, params: CaptureDisplayParams) !mcp.ToolResult {
    const b64 = (try capturePngBase64(st, ctx.arena, params.fallback_placeholder)) orelse {
        return mcp.ToolResult.errTextAlloc(ctx.arena, "No active display framebuffer available");
    };
    return mcp.ToolResult.imageAlloc(ctx.arena, b64, "image/png");
}

fn handleLabCapture(st: *BridgeState, ctx: *mcp.RequestContext, params: LabCaptureParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    switch (params.kind) {
        .logic => {
            const reply = st.link.call(lab.LogicSnapshotReply, lab.LogicSnapshotArgs, .lab_logic_snapshot, .{
                .since_ns = params.since_ns,
                .until_ns = params.until_ns,
                .max_events = params.max_events,
                .format = .json,
            }) catch |err| {
                const msg = try std.fmt.allocPrint(ctx.arena, "lab_logic_snapshot RPC failed: {s}", .{@errorName(err)});
                return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
            };
            return mcp.ToolResult.textAlloc(ctx.arena, try ctx.arena.dupe(u8, reply.data));
        },
        .audio => {
            const reply = st.link.call(lab.AudioPollReply, lab.AudioPollArgs, .lab_audio_poll, .{
                .since_seq = params.since_seq,
                .max_samples = params.max_events,
            }) catch |err| {
                const msg = try std.fmt.allocPrint(ctx.arena, "lab_audio_poll RPC failed: {s}", .{@errorName(err)});
                return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
            };
            const pcm_b64 = try encodeBase64(ctx.arena, reply.pcm_le16);
            return BridgeState.jsonToolResult(ctx, .{
                .kind = "audio",
                .sample_rate = reply.sample_rate,
                .channels = reply.channels,
                .bits_per_sample = reply.bits_per_sample,
                .next_seq = reply.next_seq,
                .dropped_samples = reply.dropped_samples,
                .samples = reply.pcm_le16.len / 2,
                .bytes = reply.pcm_le16.len,
                .pcm_le16_base64 = pcm_b64,
            });
        },
        .coverage => {
            const reply = st.link.call(
                coverage.SnapshotReply,
                proto.CoreOnly,
                .coverage_snapshot,
                .{ .core = core },
            ) catch |err| {
                const msg = try std.fmt.allocPrint(ctx.arena, "coverage_snapshot RPC failed: {s}", .{@errorName(err)});
                return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
            };
            return mcp.ToolResult.textAlloc(ctx.arena, try ctx.arena.dupe(u8, reply.json));
        },
        .uart_tail => {
            if (st.link.call(ext_wire.UartTailReply, ext_wire.UartTailAsk, .uart_tail, .{
                .channel = ext_wire.channel_all,
                .since_seq = params.since_seq,
                .max_bytes = @min(params.max_events * 16, ext_wire.max_console_blob),
            })) |reply| {
                return BridgeState.jsonToolResult(ctx, .{
                    .kind = "uart_tail",
                    .next_seq = reply.next_seq,
                    .dropped = reply.dropped,
                    .text = try ctx.arena.dupe(u8, reply.bytes),
                });
            } else |_| {
                const text = try ctx.arena.dupe(u8, st.link.uart_ring.items);
                return BridgeState.jsonToolResult(ctx, .{ .kind = "uart_tail", .text = text });
            }
        },
    }
}

fn handleHardwareMutate(st: *BridgeState, ctx: *mcp.RequestContext, params: HardwareMutateParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    const ack: proto.Ack = switch (params.action) {
        .plug => try st.link.call(proto.Ack, proto.PartSpec, .plug, .{ .core = core, .text = params.spec }),
        .unplug => try st.link.call(proto.Ack, proto.PartSpec, .unplug, .{ .core = core, .text = params.spec }),
        .set_fault => try st.link.call(proto.Ack, proto.PartSpec, .set_fault, .{ .core = core, .text = params.spec }),
        .clear_fault => try st.link.call(
            proto.Ack,
            proto.PartSpec,
            .clear_fault,
            .{ .core = core, .text = params.spec },
        ),
        .input_tap => try st.link.call(proto.Ack, proto.ScheduleInput, .input, .{
            .core = core,
            .at_ns = params.at_ns,
            .kind = .tap,
            .x = params.x,
            .y = params.y,
        }),
        .input_button => try st.link.call(proto.Ack, proto.ScheduleInput, .input, .{
            .core = core,
            .at_ns = params.at_ns,
            .kind = .button,
            .button = params.button,
        }),
    };
    return BridgeState.jsonToolResult(ctx, .{ .action = @tagName(params.action), .accepted = ack.accepted != 0 });
}

fn handleWriteState(st: *BridgeState, ctx: *mcp.RequestContext, params: WriteStateParams) !mcp.ToolResult {
    const core = state_mod.toProtoCore(params.core);
    switch (params.kind) {
        .register => {
            const name = params.register orelse return error.InvalidParams;
            const val = params.value orelse return error.InvalidParams;
            const reg = std.meta.stringToEnum(proto.Register, name) orelse return error.InvalidParams;
            const ack = try st.link.call(proto.Ack, proto.WriteRegister, .write_register, .{
                .core = core,
                .register = reg,
                .value = val,
            });
            return BridgeState.jsonToolResult(ctx, .{ .written = ack.accepted != 0, .register = name, .value = val });
        },
        .memory => {
            const addr = params.address orelse return error.InvalidParams;
            const hex = params.hex_bytes orelse return error.InvalidParams;
            if (hex.len == 0 or (hex.len & 1) != 0 or hex.len > 128 * 1024) return error.InvalidParams;
            const bytes = try ctx.arena.alloc(u8, hex.len / 2);
            _ = std.fmt.hexToBytes(bytes, hex) catch return error.InvalidParams;
            const ack = try st.link.call(proto.Ack, proto.WriteMemory, .write_memory, .{
                .core = core,
                .address = addr,
                .bytes = bytes,
            });
            return BridgeState.jsonToolResult(ctx, .{
                .written = ack.accepted != 0,
                .address = addr,
                .bytes = bytes.len,
            });
        },
    }
}
