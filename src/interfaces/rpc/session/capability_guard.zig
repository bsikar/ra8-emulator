//! Comptime-exhaustive 64-bit capability guard replacing the blunt `read_only` switch
//! (RFC 0001 Rev 2 §6.2, RA8EMU-1504). Every RPC opcode across all 10 route tables must
//! declare an explicit `RoutePolicy`; any unclassified opcode fails compilation.
const std = @import("std");

const audit = @import("../audit.zig");
const caps = @import("capabilities.zig");
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");

pub const RoutePolicy = caps.RoutePolicy;

/// Exhaustive compile-time authorization policy for every RPC opcode.
/// Unclassified opcodes fail compilation via `@compileError`.
pub fn policyFor(comptime id: u16) RoutePolicy {
    if (comptime emuReadOrControlPolicy(id)) |pol| return pol;
    if (comptime emuMutateOrHostPolicy(id)) |pol| return pol;
    @compileError(std.fmt.comptimePrint("capability_guard.policyFor: unclassified RPC opcode 0x{x:0>4}", .{id}));
}

fn emuReadOrControlPolicy(comptime id: u16) ?RoutePolicy {
    return switch (id) {
        0x0105,
        0x0107,
        0x010d,
        0x010e,
        0x010f,
        0x011a,
        0x011c,
        0x011d,
        0x011e,
        0x0120,
        0x0121,
        0x0127,
        0x0128,
        0x0129,
        0x012a,
        0x012f,
        0x01a0,
        0x01a1,
        0x01a3,
        => .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        0x0122,
        0x012e,
        0x0130,
        0x0135,
        0x0139,
        0x013b,
        0x013c,
        0x01a9,
        0x01ab,
        => .{ .required = .{ .emu_read_analysis = true }, .allowed_on_shadow = true, .audit_level = .none },
        0x01ad, 0x01ae => .{
            .required = .{ .emu_read_media = true },
            .allowed_on_shadow = true,
            .audit_level = .none,
        },
        0x0101, 0x0102, 0x0103, 0x0104, 0x0110, 0x0111, 0x0117, 0x012b, 0x0138 => .{
            .required = .{ .emu_exec_control = true },
            .needs_live_lease = true,
            .allowed_on_shadow = true,
        },
        0x0109, 0x010a, 0x010b, 0x010c, 0x0112, 0x0123, 0x0137 => .{
            .required = .{ .emu_breakpoints = true },
            .needs_live_lease = true,
            .allowed_on_shadow = true,
        },
        0x012c, 0x012d, 0x0131, 0x0132, 0x0133, 0x0134, 0x013a, 0x01a2, 0x01a8 => .{
            .required = .{ .emu_time_travel = true },
            .needs_live_lease = true,
            .allowed_on_shadow = true,
        },
        else => null,
    };
}

fn emuMutateOrHostPolicy(comptime id: u16) ?RoutePolicy {
    return switch (id) {
        0x0106, 0x0108, 0x011f, 0x0136, 0x013d, 0x013e, 0x01a6, 0x01a7, 0x01aa, 0x01ac => .{
            .required = .{ .emu_state_mutate = true },
            .needs_live_lease = true,
            .allowed_on_shadow = true,
            .audit_level = .full,
        },
        0x0113, 0x0114, 0x0115, 0x0116, 0x011b => .{
            .required = .{ .emu_fault_inject = true },
            .needs_live_lease = true,
            .allowed_on_shadow = true,
            .audit_level = .full,
        },
        0x0100, 0x0124, 0x0125, 0x0126, 0x013f, 0x01a4, 0x01a5 => .{
            .required = .{ .emu_lifecycle = true },
            .needs_live_lease = true,
            .audit_level = .full,
        },
        0x0118, 0x0119 => .{ .required = .{ .emu_state_files = true }, .needs_live_lease = true, .audit_level = .full },
        0x0140, 0x0141, 0x0142, 0x0148, 0x0149, 0x014c, 0x0150, 0x0151, 0x0152 => .{
            .required = .{ .workspace_read = true },
        },
        0x0143, 0x0144, 0x0145, 0x0146, 0x0147, 0x014a, 0x014b, 0x014d, 0x014e, 0x014f => .{
            .required = .{ .workspace_write = true },
            .audit_level = .full,
        },
        0x0160, 0x0161, 0x0162, 0x0170, 0x0171, 0x0172, 0x0173 => .{
            .required = .{ .host_build = true },
            .audit_level = .full,
        },
        0x0180, 0x0181 => .{ .required = .{ .artifacts_export = true } },
        0x0182, 0x0183, 0x0184, 0x0185 => .{
            .required = .{ .artifacts_import = true },
            .needs_live_lease = true,
            .audit_level = .full,
        },
        0x0190 => .{ .required = .{ .hw_targets_read = true } },
        0x0191, 0x0192, 0x0193, 0x0194, 0x0195, 0x0196, 0x0197 => .{
            .required = .{ .hw_targets_control = true },
            .audit_level = .full,
        },
        0x01b0, 0x01b1, 0x01b2, 0x01b3 => .{ .required = .{ .host_shell = true }, .audit_level = .full },
        0x01c0 => .{ .required = .{ .custodian_read = true } },
        0x01c1, 0x01c2, 0x01c3, 0x01c4 => .{ .required = .{ .custodian_admin = true }, .audit_level = .full },
        else => null,
    };
}

/// True if `id` is a pure emulator read method (never leaks workspace/artifacts/targets).
pub fn isEmulatorReadMethod(comptime id: u16) bool {
    const policy = comptime policyFor(id);
    return !policy.needs_live_lease and caps.presets.mcp_observer.contains(policy.required);
}

/// Legacy read-only observer check used for backwards-compatible `--read-only` / `err_read_only`.
pub fn isReadOnlyMethod(id: u16) bool {
    return switch (id) {
        0x0105,
        0x0107,
        0x010d,
        0x010e,
        0x010f,
        0x011a,
        0x011c,
        0x011d,
        0x011e,
        0x0120,
        0x0121,
        0x0122,
        0x0127,
        0x0128,
        0x0129,
        0x012a,
        0x012e,
        0x012f,
        0x0130,
        0x0135,
        0x0139,
        0x013b,
        0x013c,
        0x01a0,
        0x01a1,
        0x01a3,
        0x01a9,
        0x01ab,
        0x01ad,
        0x01ae,
        => true,
        else => false,
    };
}

/// Wrap every `{ method_id, handler }` pair in `raw_routes` with exhaustive capability,
/// epoch, quota, Human-Always-Wins lease, and hash-chained audit enforcement.
pub fn wrapAll(comptime raw_routes: anytype) WrappedTuple(@TypeOf(raw_routes), raw_routes) {
    @setEvalBranchQuota(40_000);
    var out: WrappedTuple(@TypeOf(raw_routes), raw_routes) = undefined;
    inline for (raw_routes, 0..) |entry, i| {
        const id: u16 = entry[0];
        out[i] = .{ id, wrapHandler(id, entry[1]) };
    }
    return out;
}

fn wrapHandler(comptime method_id: u16, comptime handler: anytype) @TypeOf(handler) {
    const policy = comptime policyFor(method_id);
    const info = @typeInfo(@TypeOf(handler)).@"fn";
    const Args = info.param_types[1].?;
    const Ret = info.return_type.?;
    return struct {
        fn call(context: *handlers.Context, args: Args) Ret {
            if (checkAccess(context, method_id, policy, args)) |deny_code| {
                return .{ .err = @fromBackingInt(deny_code) };
            }
            const out = handler(context, args);
            afterDispatch(context, method_id, policy, out == .ok);
            return out;
        }
    }.call;
}

fn checkAccess(context: *handlers.Context, comptime id: u16, comptime policy: RoutePolicy, args: anytype) ?u16 {
    if (context.read_only and !comptime isReadOnlyMethod(id)) {
        emitAudit(context, id, .rpc_denied, "read_only");
        return proto.app_codes.err_read_only;
    }
    if (!context.principal.effectiveCaps().contains(policy.required)) {
        emitAudit(context, id, .rpc_denied, "forbidden");
        return proto.app_codes.err_forbidden;
    }
    if (context.expected_epoch) |want| {
        if (context.session) |sess| {
            if (sess.state_epoch != want) return proto.app_codes.err_epoch_mismatch;
        }
    }
    if (!checkQuotas(context, id, args)) {
        emitAudit(context, id, .quota_exceeded, "quota_exceeded");
        return proto.app_codes.err_quota_exceeded;
    }
    if (policy.needs_live_lease) {
        if (!checkLiveLease(context, id)) return proto.app_codes.err_lease_required;
    }
    return null;
}

fn checkQuotas(context: *handlers.Context, comptime id: u16, args: anytype) bool {
    if (!context.principal.is_mcp and !context.principal.kind.isMcp()) return true;
    const now = nowNs(context);
    context.quota_tracker.consumeRequest(context.principal.quotas, now) catch return false;
    return checkMethodQuota(context, id, args, now);
}

fn checkMethodQuota(context: *handlers.Context, comptime id: u16, args: anytype, now: u64) bool {
    if (!checkExecOrMemQuota(context, id, args, now)) return false;
    return checkReadBoundQuota(context, id, args);
}

fn checkExecOrMemQuota(context: *handlers.Context, comptime id: u16, args: anytype, now: u64) bool {
    const Args = @TypeOf(args);
    if (comptime id == 0x0101 and @hasField(Args, "budget")) {
        audit.QuotaTracker.checkRunBudget(context.principal, args.budget) catch return false;
    }
    if (comptime id == 0x0107 and @hasField(Args, "length")) {
        context.quota_tracker.checkMemoryRead(context.principal.quotas, args.length, now) catch return false;
    }
    return true;
}

fn checkReadBoundQuota(context: *handlers.Context, comptime id: u16, args: anytype) bool {
    const Args = @TypeOf(args);
    if (comptime (id == 0x012f or id == 0x01a0) and @hasField(Args, "count")) {
        audit.QuotaTracker.checkDisasmCount(context.principal.quotas, args.count) catch return false;
    }
    if (comptime (id == 0x011d or id == 0x0120) and @hasField(Args, "limit")) {
        audit.QuotaTracker.checkStackDepth(context.principal.quotas, args.limit) catch return false;
    }
    return true;
}
fn checkLiveLease(context: *handlers.Context, comptime id: u16) bool {
    const mgr = context.lease_manager orelse return true;
    if (context.principal.bypassesLiveLease()) return true;
    const now: i96 = @intCast(nowNs(context));
    if (context.principal.effectiveCaps().lease_preempt) {
        if (mgr.preemptForHuman(context.principal.id, now)) {
            emitAudit(context, id, .lease_preempt, "preempted");
        }
        return true;
    }
    if (mgr.holdsLease(context.principal.id, now)) return true;
    emitAudit(context, id, .rpc_denied, "lease_required");
    return false;
}

fn afterDispatch(context: *handlers.Context, comptime id: u16, comptime policy: RoutePolicy, ok: bool) void {
    if (ok and policy.needs_live_lease) {
        if (context.session) |sess| _ = sess.bumpEpoch();
    }
    if (policy.audit_level != .none) {
        emitAudit(context, id, if (ok) .rpc_ok else .rpc_denied, if (ok) "ok" else "err");
    }
}

fn emitAudit(context: *handlers.Context, id: u16, event: audit.EventKind, outcome: []const u8) void {
    const log = context.audit_log orelse return;
    log.record(.{
        .ts_ns = nowNs(context),
        .principal = context.principal.id,
        .kind = context.principal.kind,
        .event = event,
        .method = id,
        .outcome = outcome,
    }) catch |err| {
        std.log.warn("audit: record failed for 0x{x:0>4}: {s}", .{ id, @errorName(err) });
    };
}

fn nowNs(context: *const handlers.Context) u64 {
    const clk = context.host_clock orelse return 1;
    return clk.nowFn(clk.context);
}

fn WrappedTuple(comptime T: type, comptime raw_routes: T) type {
    @setEvalBranchQuota(40_000);
    var fields: [raw_routes.len]type = undefined;
    for (raw_routes, 0..) |entry, i| {
        const id: u16 = entry[0];
        fields[i] = @TypeOf(.{ id, wrapHandler(id, entry[1]) });
    }
    return @Tuple(&fields);
}

test "capability_guard denies workspace, artifacts, targets, and shell to MCP presets" {
    const forbidden_for_mcp = [_]u16{ 0x0140, 0x0142, 0x0152, 0x0160, 0x0180, 0x0190, 0x01b0, 0x01c0 };
    inline for (forbidden_for_mcp) |op| {
        const pol = comptime policyFor(op);
        try std.testing.expect(!caps.mcp_hard_ceiling.contains(pol.required));
        try std.testing.expect(!isReadOnlyMethod(op));
    }
    try std.testing.expect(isReadOnlyMethod(0x0105));
    try std.testing.expect(isReadOnlyMethod(0x01ab));
    try std.testing.expect(isReadOnlyMethod(0x01ad));
    try std.testing.expect(!isReadOnlyMethod(0x01ac));
}
