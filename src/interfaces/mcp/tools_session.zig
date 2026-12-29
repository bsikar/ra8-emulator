//! Session, Lease, and CI Capsule MCP tools (5 tools):
//! `ra8_session_info`, `ra8_load_elf`, `ra8_open_failure_capsule`,
//! `ra8_reset_image`, `ra8_lease_manage`.
const mcp = @import("mcp");
const ra8_rpc = @import("ra8_rpc");
const sandbox = @import("sandbox.zig");
const state_mod = @import("state.zig");
const std = @import("std");

const BridgeState = state_mod.BridgeState;
const ext_wire_a = ra8_rpc.session.ext_wire_analysis;
const lease_rpc = ra8_rpc.session.lease_handlers;
const lifecycle = ra8_rpc.session.lifecycle;
const proto = ra8_rpc.session.rpc;

const SessionInfoParams = struct {
    include_cores: bool = true,
    pub const mcp_meta = .{
        .description = "Query current emulator session status, loaded machine, and timeline summary",
        .fields = .{
            .include_cores = .{ .description = "Include attached core list when a session is loaded" },
        },
    };
};

const LoadElfParams = struct {
    core: state_mod.CoreArg = .cpu0,
    path: ?[]const u8 = null,
    elf_base64: ?[]const u8 = null,
    pub const mcp_meta = .{
        .description = "Load an ARM32 ELF via --elf-root relative path or base64 (auto-chunked > 1 MiB)",
        .fields = .{
            .core = .{ .description = "Target core (cpu0 or cpu1)" },
            .path = .{ .description = "Relative ELF path inside --elf-root jail" },
            .elf_base64 = .{ .description = "Base64-encoded ARM32 ELF payload (<= 16 MiB)" },
        },
    };
};

const OpenCapsuleParams = struct {
    path: []const u8,
    pub const mcp_meta = .{
        .description = "Mount an RFC 0002 .ra8bundle failure capsule under --elf-root",
        .fields = .{
            .path = .{ .description = "Relative .ra8bundle path inside --elf-root jail" },
        },
    };
};

const ResetImageParams = struct {
    core: state_mod.CoreArg = .cpu0,
    pub const mcp_meta = .{
        .description = "Reset the active firmware image on the target core",
        .fields = .{
            .core = .{ .description = "Target core (cpu0 or cpu1)" },
        },
    };
};

const LeaseAction = enum { status, acquire, renew, release };
const LeaseParams = struct {
    action: LeaseAction = .status,
    ttl_seconds: u32 = 60,
    pub const mcp_meta = .{
        .description = "Inspect, acquire, renew, or release a human-preemptible live Write Lease",
        .fields = .{
            .action = .{ .description = "Lease operation (status, acquire, renew, release)" },
            .ttl_seconds = .{
                .description = "Requested lease TTL in seconds (capped at 60)",
                .minimum = 1,
                .maximum = 60,
            },
        },
    };
};

pub fn register(router: *mcp.Router, st: *BridgeState) !void {
    try router.addToolWithContext(BridgeState, SessionInfoParams, void, .{
        .name = "ra8_session_info",
        .description = "Return loaded session status, machine, sandbox posture, and virtual clock",
        .annotations = .{ .readOnlyHint = true, .idempotentHint = true, .openWorldHint = false },
    }, st, handleSessionInfo);

    try router.addToolWithContext(BridgeState, LoadElfParams, void, .{
        .name = "ra8_load_elf",
        .description = "Load an ARM32 ELF via --elf-root relative path or base64 payload (auto-chunks > 1 MiB)",
        .annotations = .{ .readOnlyHint = false, .destructiveHint = true, .openWorldHint = false },
    }, st, handleLoadElf);

    try router.addToolWithContext(BridgeState, OpenCapsuleParams, void, .{
        .name = "ra8_open_failure_capsule",
        .description = "Mount an RFC 0002 .ra8bundle failure capsule primed at crash cycle",
        .annotations = .{ .readOnlyHint = false, .destructiveHint = true, .openWorldHint = false },
    }, st, handleOpenCapsule);

    try router.addToolWithContext(BridgeState, ResetImageParams, void, .{
        .name = "ra8_reset_image",
        .description = "Reset the loaded firmware image back to reset vector",
        .annotations = .{ .readOnlyHint = false, .destructiveHint = true, .openWorldHint = false },
    }, st, handleResetImage);

    try router.addToolWithContext(BridgeState, LeaseParams, void, .{
        .name = "ra8_lease_manage",
        .description = "Manage human-preemptible live Write Lease on shared daemons",
        .annotations = .{ .readOnlyHint = false, .idempotentHint = true, .openWorldHint = false },
    }, st, handleLeaseManage);
}

fn syncLeaseHeld(st: *BridgeState) void {
    if (st.link.call(lease_rpc.LeaseReply, lease_rpc.LeaseStatusAsk, .lease_status, .{}) catch null) |lr| {
        st.lease_held = lr.held_by_self != 0;
    }
}

fn handleSessionInfo(st: *BridgeState, ctx: *mcp.RequestContext, params: SessionInfoParams) !mcp.ToolResult {
    const status = try st.link.call(lifecycle.Status, struct {}, .session_status, .{});
    const machine = try ctx.arena.dupe(u8, status.machine);
    const loaded = status.loaded != 0;
    var now_ns: u64 = 0;
    var core_count: u32 = 0;
    if (loaded) {
        const now_res = st.link.call(proto.U64, proto.Now, .now, .{ .core = .cpu0 }) catch null;
        if (now_res) |t| now_ns = t.value;
        if (params.include_cores) {
            const cl_res = st.link.call(proto.CoreList, struct {}, .list_cores, .{}) catch null;
            if (cl_res) |cl| core_count = cl.count;
        }
    }
    syncLeaseHeld(st);
    return BridgeState.jsonToolResult(ctx, .{
        .loaded = loaded,
        .machine = machine,
        .mode = @tagName(st.link.mode),
        .now_ns = now_ns,
        .core_count = core_count,
        .zero_host_hooks = st.link.hasZeroHostHooks(),
        .lease_held = st.lease_held,
    });
}

fn handleLoadElf(st: *BridgeState, ctx: *mcp.RequestContext, params: LoadElfParams) !mcp.ToolResult {
    const elf_bytes: []u8 = if (params.path) |rel| blk: {
        const jail = st.elf_jail orelse return mcp.ToolResult.errTextAlloc(
            ctx.arena,
            "No --elf-root configured for path loading",
        );
        break :blk jail.readElf(ctx.arena, rel) catch |err| {
            const msg = try std.fmt.allocPrint(ctx.arena, "ELF jail rejected path: {s}", .{@errorName(err)});
            return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
        };
    } else if (params.elf_base64) |b64| blk: {
        const dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64) catch return error.InvalidParams;
        if (dec_len > sandbox.max_elf_bytes) return mcp.ToolResult.errTextAlloc(ctx.arena, "ELF exceeds 16 MiB cap");
        const buf = try ctx.arena.alloc(u8, dec_len);
        std.base64.standard.Decoder.decode(buf, b64) catch return error.InvalidParams;
        sandbox.validateArm32Elf(buf) catch return mcp.ToolResult.errTextAlloc(ctx.arena, "Invalid ARM32 ELF header");
        break :blk buf;
    } else return error.InvalidParams;

    try st.link.loadElfBytes(state_mod.toProtoCore(params.core), elf_bytes);
    return BridgeState.jsonToolResult(ctx, .{
        .loaded = true,
        .core = @tagName(params.core),
        .bytes = elf_bytes.len,
        .chunked = elf_bytes.len > 512 * 1024,
    });
}

fn handleOpenCapsule(st: *BridgeState, ctx: *mcp.RequestContext, params: OpenCapsuleParams) !mcp.ToolResult {
    const jail = st.elf_jail orelse {
        return mcp.ToolResult.errTextAlloc(ctx.arena, "No --elf-root configured for failure capsules");
    };
    const bundle_bytes = jail.readBoundedFile(ctx.arena, params.path, sandbox.max_capsule_bytes) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "Capsule rejected by jail: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    if (bundle_bytes.len > ext_wire_a.max_blob) {
        return mcp.ToolResult.errTextAlloc(ctx.arena, "Capsule exceeds open_failure_capsule payload limit");
    }
    const reply = st.link.call(
        ext_wire_a.OpenFailureCapsuleReply,
        ext_wire_a.OpenFailureCapsuleAsk,
        .open_failure_capsule,
        .{ .bundle_bytes = bundle_bytes },
    ) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "open_failure_capsule RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    return BridgeState.jsonToolResult(ctx, .{
        .mounted = reply.accepted != 0,
        .bytes = bundle_bytes.len,
        .core_count = reply.core_count,
        .pc = reply.pc,
        .virtual_ns = reply.virtual_ns,
        .has_recording = reply.has_recording != 0,
        .part = try ctx.arena.dupe(u8, reply.part),
    });
}

fn handleResetImage(st: *BridgeState, ctx: *mcp.RequestContext, params: ResetImageParams) !mcp.ToolResult {
    const ack = try st.link.call(
        proto.Ack,
        proto.CoreOnly,
        .reset_image,
        .{ .core = state_mod.toProtoCore(params.core) },
    );
    return BridgeState.jsonToolResult(ctx, .{ .reset = ack.accepted != 0, .core = @tagName(params.core) });
}

fn handleLeaseManage(st: *BridgeState, ctx: *mcp.RequestContext, params: LeaseParams) !mcp.ToolResult {
    const ttl = @min(@max(params.ttl_seconds, 1), lease_rpc.max_ttl_seconds);
    const reply = (switch (params.action) {
        .status => st.link.call(lease_rpc.LeaseReply, lease_rpc.LeaseStatusAsk, .lease_status, .{}),
        .acquire => st.link.call(lease_rpc.LeaseReply, lease_rpc.LeaseAcquireAsk, .lease_acquire, .{
            .ttl_seconds = ttl,
            .cleanup_on_release = 1,
        }),
        .renew => st.link.call(lease_rpc.LeaseReply, lease_rpc.LeaseRenewAsk, .lease_renew, .{
            .ttl_seconds = ttl,
        }),
        .release => st.link.call(lease_rpc.LeaseReply, lease_rpc.LeaseReleaseAsk, .lease_release, .{}),
    }) catch |err| {
        const msg = try std.fmt.allocPrint(ctx.arena, "lease_manage RPC failed: {s}", .{@errorName(err)});
        return mcp.ToolResult.errTextAlloc(ctx.arena, msg);
    };
    st.lease_held = reply.held_by_self != 0;
    return BridgeState.jsonToolResult(ctx, .{
        .action = @tagName(params.action),
        .active = reply.active != 0,
        .lease_held = st.lease_held,
        .preempted = reply.preempted != 0,
        .ttl_remaining_ms = reply.ttl_remaining_ms,
        .idle_remaining_ms = reply.idle_remaining_ms,
        .holder = try ctx.arena.dupe(u8, reply.holder),
        .mode = @tagName(st.link.mode),
    });
}
