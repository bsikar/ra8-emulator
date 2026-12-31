//! Comptime-exhaustive 64-bit capability guard replacing the blunt `read_only` switch
//! (RFC 0001 Rev 2 section 6.2, RA8EMU-1504). Every RPC opcode across all 10 route tables must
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
        0x01d0,
        0x01d1,
        0x01d6,
        0x01d7,
        0x01d8,
        0x01dc,
        0x01e0,
        => .{ .required = .{ .emu_read_core = true }, .allowed_on_shadow = true, .audit_level = .none },
        0x01e1, 0x01e2, 0x01e3 => .{
            .required = .{ .lease_request = true },
            .allowed_on_shadow = true,
            .audit_level = .meta,
        },
        0x0122,
        0x012e,
        0x0130,
        0x0135,
        0x0139,
        0x013b,
        0x013c,
        0x01a9,
        0x01ab,
        0x01d3,
        0x01d4,
        0x01d5,
        0x01d9,
        0x01db,
        0x01dd,
        => .{ .required = .{ .emu_read_analysis = true }, .allowed_on_shadow = true, .audit_level = .none },
        0x01ad, 0x01ae, 0x01d2 => .{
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
        0x01da, 0x01df => .{
            .required = .{ .emu_speculative_fork = true },
            .allowed_on_shadow = true,
            .audit_level = .none,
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
        0x0113, 0x0114, 0x0115, 0x0116 => .{
            .required = .{ .emu_fault_inject = true },
            .needs_live_lease = true,
            .allowed_on_shadow = true,
            .audit_level = .full,
        },
        0x011b => .{ .required = .{ .host_media = true }, .needs_live_lease = true, .audit_level = .full },
        0x0100, 0x0124, 0x0125, 0x0126, 0x013f, 0x01a4, 0x01a5, 0x01de => .{
            .required = .{ .emu_lifecycle = true },
            .needs_live_lease = true,
            .audit_level = .full,
        },
        0x0118, 0x0119 => .{ .required = .{ .emu_state_files = true }, .needs_live_lease = true, .audit_level = .full },
        0x0180, 0x0181 => .{ .required = .{ .artifacts_export = true } },
        0x0182, 0x0183, 0x0184, 0x0185 => .{
            .required = .{ .artifacts_import = true },
            .needs_live_lease = true,
            .audit_level = .full,
        },
        0x0190 => .{ .required = .{ .hw_targets_read = true } },
        0x0191, 0x0192, 0x0193, 0x0194, 0x0195, 0x0196 => .{
            .required = .{ .hw_targets_control = true },
            .audit_level = .full,
        },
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
        0x01d0,
        0x01d1,
        0x01d2,
        0x01d3,
        0x01d4,
        0x01d5,
        0x01d6,
        0x01d7,
        0x01d8,
        0x01d9,
        0x01db,
        0x01dc,
        0x01dd,
        0x01e0,
        => true,
        else => false,
    };
}

/// Wrap every `{ method_id, handler }` pair in `raw_routes` with exhaustive capability,
/// epoch, quota, Human-Always-Wins lease, and hash-chained audit enforcement.
pub fn wrapAll(comptime raw_routes: anytype) WrappedTuple(@TypeOf(raw_routes), raw_routes) {
    @setEvalBranchQuota(160_000);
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
            if (!afterDispatch(context, method_id, policy, out == .ok, args)) {
                return .{ .err = @fromBackingInt(proto.app_codes.err_forbidden) };
            }
            return out;
        }
    }.call;
}

fn checkAccess(context: *handlers.Context, comptime id: u16, comptime policy: RoutePolicy, args: anytype) ?u16 {
    if (checkPolicyAndCaps(context, id, policy, args)) |deny_code| return deny_code;
    if (checkEpochMismatch(context)) return proto.app_codes.err_epoch_mismatch;
    if (!checkQuotas(context, id, args)) {
        _ = emitAudit(context, id, .quota_exceeded, "quota_exceeded", args);
        return proto.app_codes.err_quota_exceeded;
    }
    if (policy.needs_live_lease and !checkLiveLease(context, id, args)) {
        return proto.app_codes.err_lease_required;
    }
    if (policy.audit_level != .none and isStrictAudit(context)) {
        if (!emitAudit(context, id, .rpc_ok, "strict_allow", args)) return proto.app_codes.err_forbidden;
    }
    return null;
}

fn checkPolicyAndCaps(context: *handlers.Context, comptime id: u16, comptime policy: RoutePolicy, args: anytype) ?u16 {
    if (context.read_only and !comptime isReadOnlyMethod(id)) {
        _ = emitAudit(context, id, .rpc_denied, "read_only", args);
        return proto.app_codes.err_read_only;
    }
    if (context.principal.on_shadow and !policy.allowed_on_shadow) {
        _ = emitAudit(context, id, .rpc_denied, "shadow_forbidden", args);
        return proto.app_codes.err_forbidden;
    }
    if (!context.principal.effectiveCaps().contains(policy.required)) {
        _ = emitAudit(context, id, .rpc_denied, "forbidden", args);
        return proto.app_codes.err_forbidden;
    }
    return null;
}

fn checkEpochMismatch(context: *const handlers.Context) bool {
    const want = context.expected_epoch orelse return false;
    const sess = context.session orelse return false;
    return sess.state_epoch != want;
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
    if (comptime (id == 0x0117 or id == 0x012b) and @hasField(Args, "ns")) {
        audit.QuotaTracker.checkAdvanceBudget(context.principal, args.ns) catch return false;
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
fn checkLiveLease(context: *handlers.Context, comptime id: u16, args: anytype) bool {
    const mgr = context.lease_manager orelse return true;
    if (context.principal.bypassesLiveLease()) return true;
    const now: i96 = @intCast(nowNs(context));
    if (context.principal.effectiveCaps().lease_preempt) {
        if (mgr.preemptForHuman(context.principal.id, now)) {
            _ = emitAudit(context, id, .lease_preempt, "preempted", args);
        }
        return true;
    }
    if (mgr.holdsLease(context.principal.id, now)) return true;
    _ = emitAudit(context, id, .rpc_denied, "lease_required", args);
    return false;
}

fn afterDispatch(
    context: *handlers.Context,
    comptime id: u16,
    comptime policy: RoutePolicy,
    ok: bool,
    args: anytype,
) bool {
    if (ok and policy.needs_live_lease) {
        if (context.session) |sess| _ = sess.bumpEpoch();
    }
    if (policy.audit_level == .none) return true;
    if (ok and isStrictAudit(context)) return true;
    return emitAudit(context, id, if (ok) .rpc_ok else .rpc_denied, if (ok) "ok" else "err", args);
}

fn isStrictAudit(context: *const handlers.Context) bool {
    const log = context.audit_log orelse return false;
    return log.strict;
}

fn emitAudit(context: *handlers.Context, id: u16, event: audit.EventKind, outcome: []const u8, args: anytype) bool {
    const log = context.audit_log orelse return true;
    var args_buf: [128]u8 = undefined;
    const args_bytes = encodeArgsDigest(args, &args_buf);
    log.record(.{
        .ts_ns = nowNs(context),
        .principal = context.principal.id,
        .kind = context.principal.kind,
        .event = event,
        .method = id,
        .outcome = outcome,
        .args_bytes = args_bytes,
    }) catch |err| {
        if (log.strict) return false;
        std.log.warn("audit: record failed for 0x{x:0>4}: {s}", .{ id, @errorName(err) });
    };
    return true;
}

fn encodeArgsDigest(args: anytype, out: *[128]u8) []const u8 {
    var pos: usize = 0;
    appendArgValue(args, out, &pos);
    return out[0..pos];
}

fn appendArgValue(val: anytype, out: []u8, pos: *usize) void {
    const T = @TypeOf(val);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                appendArgValue(@field(val, name), out, pos);
            }
        },
        .optional => if (val) |inner| appendArgValue(inner, out, pos) else appendBytes(out, pos, "\x00"),
        .pointer => |p| if (p.size == .slice and p.child == u8) appendBytes(out, pos, val),
        .int => appendBytes(out, pos, std.mem.asBytes(&val)),
        .@"enum" => appendBytes(out, pos, @tagName(val)),
        .bool => appendBytes(out, pos, if (val) "\x01" else "\x00"),
        else => appendBytes(out, pos, @typeName(T)),
    }
}

fn appendBytes(out: []u8, pos: *usize, bytes: []const u8) void {
    const avail = out.len - pos.*;
    const n = @min(avail, bytes.len);
    if (n == 0) return;
    @memcpy(out[pos.*..][0..n], bytes[0..n]);
    pos.* += n;
}

fn nowNs(context: *const handlers.Context) u64 {
    const clk = context.host_clock orelse return 1;
    return clk.nowFn(clk.context);
}

fn WrappedTuple(comptime T: type, comptime raw_routes: T) type {
    @setEvalBranchQuota(160_000);
    var fields: [raw_routes.len]type = undefined;
    for (raw_routes, 0..) |entry, i| {
        const id: u16 = entry[0];
        fields[i] = @TypeOf(.{ id, wrapHandler(id, entry[1]) });
    }
    return @Tuple(&fields);
}

test "capability_guard denies artifacts, targets, custodian, and host_media (0x011b) to MCP presets" {
    const forbidden_for_mcp = [_]u16{ 0x011b, 0x0180, 0x0190, 0x01c0 };
    try std.testing.expect(!policyFor(0x011b).allowed_on_shadow);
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

test "capability_guard enforces allowed_on_shadow, strict audit fail-closed, and non-empty args_sha256" {
    const FailingSink = struct {
        fn write(_: *anyopaque, _: []const u8) anyerror!void {
            return error.DiskFull;
        }
    };
    const Spy = struct {
        var called: bool = false;
        fn writeReg(_: *handlers.Context, _: proto.WriteRegister) handlers.Ack {
            called = true;
            return .{ .ok = .{ .accepted = 1 } };
        }
        fn snap(_: *handlers.Context, _: proto.StatePath) handlers.Ack {
            called = true;
            return .{ .ok = .{ .accepted = 1 } };
        }
    };
    const wrapped = wrapAll(.{
        .{ @backingInt(proto.Method.write_register), Spy.writeReg },
        .{ 0x0118, Spy.snap },
    });

    var scratch: [64]u8 = undefined;
    var dummy_byte: u8 = 0;
    var strict_log: audit.Log = .{
        .strict = true,
        .sink = .{ .context = &dummy_byte, .writeFn = FailingSink.write },
    };
    var shadow_ctx: handlers.Context = .{
        .scratch = &scratch,
        .principal = .{
            .id = "shadow-1",
            .kind = .human_workbench,
            .caps = caps.presets.human_workbench,
            .on_shadow = true,
        },
    };
    Spy.called = false;
    const shadow_res = wrapped[1][1](&shadow_ctx, .{ .path = "a.snap" });
    try std.testing.expectEqual(proto.app_codes.err_forbidden, @backingInt(shadow_res.err));
    try std.testing.expect(!Spy.called);

    var strict_ctx: handlers.Context = .{
        .scratch = &scratch,
        .principal = .{
            .id = "human-1",
            .kind = .human_workbench,
            .caps = caps.presets.human_workbench,
        },
        .audit_log = &strict_log,
    };
    Spy.called = false;
    const strict_res = wrapped[0][1](&strict_ctx, .{ .core = .cpu0, .register = .r0, .value = 42 });
    try std.testing.expectEqual(proto.app_codes.err_forbidden, @backingInt(strict_res.err));
    try std.testing.expect(!Spy.called);

    var ok_log: audit.Log = .{};
    var ok_ctx: handlers.Context = .{
        .scratch = &scratch,
        .principal = .{
            .id = "human-1",
            .kind = .human_workbench,
            .caps = caps.presets.human_workbench,
        },
        .audit_log = &ok_log,
    };
    const r1 = wrapped[0][1](&ok_ctx, .{ .core = .cpu0, .register = .r0, .value = 1 });
    const r2 = wrapped[0][1](&ok_ctx, .{ .core = .cpu0, .register = .r0, .value = 2 });
    try std.testing.expect(r1 == .ok and r2 == .ok);
    const empty_sha = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855";
    const line1 = ok_log.ring[0].slice();
    const line2 = ok_log.ring[1].slice();
    try std.testing.expect(std.mem.indexOf(u8, line1, empty_sha) == null);
    const marker = "\"args_sha256\":\"";
    const p1 = std.mem.indexOf(u8, line1, marker).? + marker.len;
    const p2 = std.mem.indexOf(u8, line2, marker).? + marker.len;
    try std.testing.expect(!std.mem.eql(u8, line1[p1..][0..64], line2[p2..][0..64]));
}

test "capability_guard blocks 0x011b on MCP/shadow and bounds 0x0117/0x012b advance_ns for MCP" {
    const Spy = struct {
        fn setCam(_: *handlers.Context, _: proto.CameraSource) handlers.Ack {
            return .{ .ok = .{ .accepted = 1 } };
        }
        fn adv(_: *handlers.Context, _: proto.Advance) handlers.Ack {
            return .{ .ok = .{ .accepted = 1 } };
        }
    };
    const wrapped = wrapAll(.{
        .{ 0x011b, Spy.setCam },
        .{ 0x0117, Spy.adv },
        .{ 0x012b, Spy.adv },
    });
    var scratch: [64]u8 = undefined;
    var mcp_ctx: handlers.Context = .{
        .scratch = &scratch,
        .principal = .{
            .id = "mcp-fault",
            .kind = .mcp_live_fault_lab,
            .caps = caps.presets.human_workbench,
            .is_mcp = true,
            .on_shadow = true,
        },
    };
    const cam_res = wrapped[0][1](&mcp_ctx, .{ .text = "gradient" });
    try std.testing.expectEqual(proto.app_codes.err_forbidden, @backingInt(cam_res.err));

    const over_adv = wrapped[1][1](&mcp_ctx, .{ .core = .cpu0, .ns = 100_000_001 });
    try std.testing.expectEqual(proto.app_codes.err_quota_exceeded, @backingInt(over_adv.err));
    const over_async = wrapped[2][1](&mcp_ctx, .{ .core = .cpu0, .ns = 100_000_001 });
    try std.testing.expectEqual(proto.app_codes.err_quota_exceeded, @backingInt(over_async.err));
    const ok_adv = wrapped[1][1](&mcp_ctx, .{ .core = .cpu0, .ns = 1_000_000 });
    try std.testing.expect(ok_adv == .ok);
}
