//! Single comptime RPC route catalog (`catalog.zig`, RFC 0001 Rev 2 section 4.1, RA8EMU-1504).
//! Derives `server.zig`'s dispatch table and MCP eligibility metadata from one source of
//! truth while proving at `comptime` that every route is unique, capability-classified,
//! and that zero `mcp_expose == true` routes escape `mcp_hard_ceiling`.
const std = @import("std");

const audit = @import("audit.zig");
const caps = @import("session/capabilities.zig");
const guard = @import("session/capability_guard.zig");
const lease = @import("lease.zig");
const proto = @import("session/rpc.zig");
const server = @import("session/server.zig");

pub const RoutePolicy = caps.RoutePolicy;

/// Strongly-typed comptime route descriptor shared by RPC dispatch and MCP bridge.
pub fn RouteSpec(comptime Handler: type) type {
    return struct {
        id: u16,
        name: []const u8,
        policy: RoutePolicy,
        mcp_expose: bool = false,
        summary: []const u8,
        handler: Handler,
        view_decoder: ?type = null,
    };
}

/// Construct one typed `RouteSpec` entry.
pub fn route(
    comptime id: u16,
    comptime name: []const u8,
    comptime policy: RoutePolicy,
    comptime mcp_expose: bool,
    comptime summary: []const u8,
    comptime handler: anytype,
    comptime view_decoder: ?type,
) RouteSpec(@TypeOf(handler)) {
    comptime {
        if (mcp_expose and !caps.mcp_hard_ceiling.contains(policy.required)) {
            @compileError(std.fmt.comptimePrint(
                "catalog: MCP-exposed route '{s}' (0x{x:0>4}) violates mcp_hard_ceiling",
                .{ name, id },
            ));
        }
    }
    return .{
        .id = id,
        .name = name,
        .policy = policy,
        .mcp_expose = mcp_expose,
        .summary = summary,
        .handler = handler,
        .view_decoder = view_decoder,
    };
}

/// True when `id` is explicitly opted into the MCP control surface.
/// Host workbench (`workspace.*`, `build.*`, `project.*`, `targets.*`, `shell.*`,
/// `custodian.*`), state files, and raw artifact streaming remain `false` forever.
pub fn isMcpExposed(comptime id: u16) bool {
    const policy = comptime guard.policyFor(id);
    if (!caps.mcp_hard_ceiling.contains(policy.required)) return false;
    return switch (id) {
        0x01a0 => false, // legacy disassemble; MCP uses canonical 0x012f disasm
        else => true,
    };
}

/// Derive a full comptime `RouteSpec` catalog from raw `{ id, handler }` route tables,
/// asserting opcode uniqueness, exhaustive `policyFor`, and `mcp_hard_ceiling` compliance.
pub fn buildCatalog(comptime raw_routes: anytype) CatalogTuple(@TypeOf(raw_routes), raw_routes) {
    @setEvalBranchQuota(200_000);
    comptime assertUniqueIds(raw_routes);
    var out: CatalogTuple(@TypeOf(raw_routes), raw_routes) = undefined;
    inline for (raw_routes, 0..) |entry, i| {
        const id: u16 = entry[0];
        const pol = comptime guard.policyFor(id);
        const expose = comptime isMcpExposed(id);
        const name = comptime routeName(id);
        out[i] = route(id, name, pol, expose, name, entry[1], null);
    }
    return out;
}

/// Derive the wrapped `{ id, handler }` dispatch table consumed by `rpc.Server`.
pub fn dispatchTable(comptime specs: anytype) DispatchTuple(@TypeOf(specs), specs) {
    @setEvalBranchQuota(200_000);
    return guard.wrapAll(rawPairs(specs));
}

fn rawPairs(comptime specs: anytype) RawPairsTuple(@TypeOf(specs), specs) {
    @setEvalBranchQuota(160_000);
    var out: RawPairsTuple(@TypeOf(specs), specs) = undefined;
    inline for (specs, 0..) |spec, i| {
        out[i] = .{ spec.id, spec.handler };
    }
    return out;
}

fn RawPairsTuple(comptime T: type, comptime specs: T) type {
    @setEvalBranchQuota(160_000);
    var fields: [specs.len]type = undefined;
    for (specs, 0..) |spec, i| {
        fields[i] = @TypeOf(.{ spec.id, spec.handler });
    }
    return @Tuple(&fields);
}

fn DispatchTuple(comptime T: type, comptime specs: T) type {
    @setEvalBranchQuota(200_000);
    const raw = rawPairs(specs);
    return @TypeOf(guard.wrapAll(raw));
}

fn CatalogTuple(comptime T: type, comptime raw_routes: T) type {
    @setEvalBranchQuota(160_000);
    var fields: [raw_routes.len]type = undefined;
    for (raw_routes, 0..) |entry, i| {
        fields[i] = RouteSpec(@TypeOf(entry[1]));
    }
    return @Tuple(&fields);
}

fn assertUniqueIds(comptime raw_routes: anytype) void {
    @setEvalBranchQuota(200_000);
    var ids: [raw_routes.len]u16 = undefined;
    for (raw_routes, 0..) |entry, i| {
        ids[i] = entry[0];
    }
    for (ids, 0..) |a, i| {
        for (ids[i + 1 ..]) |b| {
            if (a == b) {
                @compileError(std.fmt.comptimePrint("catalog: duplicate RPC opcode 0x{x:0>4}", .{a}));
            }
        }
    }
}

fn routeName(comptime id: u16) []const u8 {
    return std.fmt.comptimePrint("rpc_0x{x:0>4}", .{id});
}

/// Count how many entries in `specs` are opted into MCP.
pub fn countMcpRoutes(comptime specs: anytype) usize {
    var count: usize = 0;
    inline for (specs) |spec| {
        if (spec.mcp_expose) count += 1;
    }
    return count;
}

test "catalog comptime invariants reject host opcodes from MCP and derive dispatch routes" {
    comptime {
        for (server.catalog_specs) |spec| {
            if (spec.mcp_expose and !caps.mcp_hard_ceiling.contains(spec.policy.required)) {
                @compileError("MCP route escaped mcp_hard_ceiling");
            }
            if (spec.id >= 0x0140 and spec.id <= 0x0197 and spec.mcp_expose) {
                @compileError("workspace/build/project/artifacts/targets must never be mcp_expose");
            }
            if (spec.id >= 0x01b0 and spec.id <= 0x01c4 and spec.mcp_expose) {
                @compileError("shell/custodian must never be mcp_expose");
            }
        }
    }
    try std.testing.expect(countMcpRoutes(server.catalog_specs) > 0);
    try std.testing.expect(!isMcpExposed(0x01b0)); // shell.open
    try std.testing.expect(!isMcpExposed(0x0142)); // workspace.read
    try std.testing.expect(!isMcpExposed(0x0180)); // artifacts.export_begin
    try std.testing.expect(!isMcpExposed(0x0190)); // targets.list
    try std.testing.expect(!isMcpExposed(0x0118)); // snapshot
    try std.testing.expect(isMcpExposed(0x0105)); // read_register
    try std.testing.expect(isMcpExposed(0x012f)); // disasm
    try std.testing.expect(!isMcpExposed(0x01a0)); // legacy disassemble
}

test "catalog dispatch enforces err_forbidden, err_lease_required, Human-Always-Wins, quotas, and audit" {
    var log: audit.Log = .{};
    var mgr: lease.Manager = .{};
    var scratch: [64]u8 = undefined;
    var ai_ctx: server.Context = .{
        .scratch = &scratch,
        .principal = .{
            .id = "ai-1",
            .kind = .mcp_live_debugger,
            .caps = caps.presets.human_workbench,
            .is_mcp = true,
        },
        .lease_manager = &mgr,
        .audit_log = &log,
    };
    inline for (server.routes) |entry| {
        if (entry[0] == 0x01b0) {
            const out = entry[1](&ai_ctx, .{ .cwd = "", .cols = 80, .rows = 24 });
            try std.testing.expectEqual(proto.app_codes.err_forbidden, @backingInt(out.err));
        } else if (entry[0] == @backingInt(proto.Method.run)) {
            const unbounded = entry[1](&ai_ctx, .{ .core = .cpu0, .mode = .run, .budget = 0 });
            try std.testing.expectEqual(proto.app_codes.err_quota_exceeded, @backingInt(unbounded.err));
            const no_lease = entry[1](&ai_ctx, .{ .core = .cpu0, .mode = .run, .budget = 1000 });
            try std.testing.expectEqual(proto.app_codes.err_lease_required, @backingInt(no_lease.err));
        }
    }
    try mgr.acquire(ai_ctx.principal, 1, null, null, true);
    var human_ctx: server.Context = .{
        .scratch = &scratch,
        .principal = .{
            .id = "human-1",
            .kind = .human_workbench,
            .caps = caps.presets.human_workbench,
        },
        .lease_manager = &mgr,
        .audit_log = &log,
    };
    inline for (server.routes) |entry| {
        if (entry[0] == @backingInt(proto.Method.write_register)) {
            _ = entry[1](&human_ctx, .{ .core = .cpu0, .register = .r0, .value = 1 });
        }
    }
    try std.testing.expect(!mgr.holdsLease("ai-1", 2));

    var dummy_session: @TypeOf(ai_ctx.session.?.*) = .{ .live = undefined, .state_epoch = 7 };
    ai_ctx.session = &dummy_session;
    ai_ctx.expected_epoch = 6;
    inline for (server.routes) |entry| {
        if (entry[0] == @backingInt(proto.Method.now)) {
            const drift = entry[1](&ai_ctx, .{ .core = .cpu0 });
            try std.testing.expectEqual(proto.app_codes.err_epoch_mismatch, @backingInt(drift.err));
        }
    }
    ai_ctx.expected_epoch = null;
    ai_ctx.session = null;
    var buf: [4096]u8 = undefined;
    const jsonl = try log.snapshotJsonl(&buf);
    try std.testing.expect((try audit.verifyChain(jsonl)) >= 3);
}
