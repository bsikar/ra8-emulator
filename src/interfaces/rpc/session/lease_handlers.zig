//! Session RPC live Write Lease handlers (`0x01E0..0x01E3`, RA8EMU-1597).
//!
//! Backs `ra8_lease_manage` with daemon-side `lease.Manager` TTL, idle timeout,
//! and Human-Always-Wins preemption instead of process-local booleans.
const std = @import("std");

const caps = @import("capabilities.zig");
const handlers = @import("handlers.zig");
const lease = @import("../lease.zig");
const observer_guard = @import("observer_guard.zig");
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");

pub const max_ttl_seconds: u32 = 60;

pub const LeaseStatusAsk = struct {};

pub const LeaseAcquireAsk = struct {
    ttl_seconds: u32 = max_ttl_seconds,
    cleanup_on_release: u8 = 1,
};

pub const LeaseRenewAsk = struct {
    ttl_seconds: u32 = max_ttl_seconds,
};

pub const LeaseReleaseAsk = struct {};

pub const LeaseReply = struct {
    active: u8,
    held_by_self: u8,
    preempted: u8,
    ttl_remaining_ms: u64,
    idle_remaining_ms: u64,
    holder: []const u8,

    pub const max_len = .{ .holder = lease.max_holder_id };
};

pub const Outcome = rpc.Outcome(LeaseReply);

pub const routes = .{
    .{ @backingInt(proto.Method.lease_status), status },
    .{ @backingInt(proto.Method.lease_acquire), acquire },
    .{ @backingInt(proto.Method.lease_renew), renew },
    .{ @backingInt(proto.Method.lease_release), release },
};

fn nowNs(context: *const handlers.Context) i96 {
    if (context.host_clock) |clk| return @intCast(clk.nowFn(clk.context));
    if (context.wall) |w| return @intCast(w.nowFn(w.context));
    return 0;
}

fn formatReply(context: *handlers.Context, mgr: *lease.Manager, now_ns: i96, preempted: bool) Outcome {
    const st = mgr.status(now_ns);
    const copy_len = @min(st.holder.len, @min(context.scratch.len, lease.max_holder_id));
    if (copy_len > 0) @memcpy(context.scratch[0..copy_len], st.holder[0..copy_len]);
    const held_by_self = st.active and std.mem.eql(u8, st.holder, context.principal.id);
    const ttl_rem_ns: i96 = if (st.active and st.expires_ns > now_ns) st.expires_ns - now_ns else 0;
    const idle_rem_ns: i96 = if (st.active and st.idle_deadline_ns > now_ns) st.idle_deadline_ns - now_ns else 0;
    return .{ .ok = .{
        .active = @intFromBool(st.active),
        .held_by_self = @intFromBool(held_by_self),
        .preempted = @intFromBool(preempted),
        .ttl_remaining_ms = @intCast(@divTrunc(ttl_rem_ns, std.time.ns_per_ms)),
        .idle_remaining_ms = @intCast(@divTrunc(idle_rem_ns, std.time.ns_per_ms)),
        .holder = context.scratch[0..copy_len],
    } };
}

fn mapLeaseError(err: lease.LeaseError) Outcome {
    return switch (err) {
        error.Forbidden => .{ .err = @fromBackingInt(@intCast(proto.app_codes.err_forbidden)) },
        error.LeaseHeldByOther, error.LeaseNotHeld => .{
            .err = @fromBackingInt(@intCast(proto.app_codes.err_lease_required)),
        },
        error.InvalidDuration, error.HolderIdTooLong => .{ .err = .bad_args },
    };
}

/// `lease_status` (`0x01E0`): inspect current live Write Lease owner and remaining TTL.
pub fn status(context: *handlers.Context, _: LeaseStatusAsk) Outcome {
    const mgr = context.lease_manager orelse return .{ .ok = .{
        .active = 0,
        .held_by_self = 0,
        .preempted = 0,
        .ttl_remaining_ms = 0,
        .idle_remaining_ms = 0,
        .holder = "",
    } };
    return formatReply(context, mgr, nowNs(context), false);
}

/// `lease_acquire` (`0x01E1`): acquire the live Write Lease (TTL 1..60s; humans preempt AI).
pub fn acquire(context: *handlers.Context, args: LeaseAcquireAsk) Outcome {
    const mgr = context.lease_manager orelse return .{ .err = @fromBackingInt(@intCast(proto.app_codes.refused)) };
    const now_ns = nowNs(context);
    const ttl_sec: u32 = @min(@max(args.ttl_seconds, 1), max_ttl_seconds);
    const ttl_ns: i96 = @as(i96, ttl_sec) * std.time.ns_per_s;
    const before = mgr.status(now_ns);
    const had_other = before.active and !std.mem.eql(u8, before.holder, context.principal.id);
    mgr.acquire(context.principal, now_ns, ttl_ns, null, args.cleanup_on_release != 0) catch |err| {
        return mapLeaseError(err);
    };
    return formatReply(context, mgr, now_ns, had_other);
}

/// `lease_renew` (`0x01E2`): extend an active lease owned by the caller.
pub fn renew(context: *handlers.Context, args: LeaseRenewAsk) Outcome {
    const mgr = context.lease_manager orelse return .{ .err = @fromBackingInt(@intCast(proto.app_codes.refused)) };
    const now_ns = nowNs(context);
    const ttl_sec: u32 = @min(@max(args.ttl_seconds, 1), max_ttl_seconds);
    const ttl_ns: i96 = @as(i96, ttl_sec) * std.time.ns_per_s;
    mgr.renew(context.principal.id, now_ns, ttl_ns) catch |err| return mapLeaseError(err);
    return formatReply(context, mgr, now_ns, false);
}

/// `lease_release` (`0x01E3`): release an active lease owned by the caller.
pub fn release(context: *handlers.Context, _: LeaseReleaseAsk) Outcome {
    const mgr = context.lease_manager orelse return .{ .err = @fromBackingInt(@intCast(proto.app_codes.refused)) };
    const now_ns = nowNs(context);
    mgr.release(context.principal.id, now_ns) catch |err| return mapLeaseError(err);
    return formatReply(context, mgr, now_ns, false);
}

test "lease opcodes 0x01E0..0x01E3 are registered in server routes and observer guard" {
    try std.testing.expect(observer_guard.isReadOnlyMethod(0x01E0));
    try std.testing.expect(!observer_guard.isReadOnlyMethod(0x01E1));
    var found: [4]bool = @splat(false);
    inline for (session_server.routes) |route| {
        if (route[0] >= 0x01E0 and route[0] <= 0x01E3) found[route[0] - 0x01E0] = true;
    }
    for (found) |ok| {
        try std.testing.expect(ok);
    }
}

test "lease RPC enforces TTL, contention, Human-Always-Wins preemption, renew, and release" {
    const Clock = struct {
        now: u64 = 1_000_000_000,
        fn read(ctx: *anyopaque) u64 {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).now;
        }
    };
    var clk: Clock = .{};
    var mgr: lease.Manager = .{};
    var scratch: [256]u8 = undefined;

    var ai1: handlers.Context = .{
        .scratch = &scratch,
        .principal = .{
            .id = "ai-1",
            .kind = .mcp_live_debugger,
            .caps = caps.presets.mcp_live_debugger,
            .is_mcp = true,
        },
        .lease_manager = &mgr,
        .host_clock = .{ .context = &clk, .nowFn = Clock.read },
    };
    var ai2 = ai1;
    ai2.principal.id = "ai-2";
    var human: handlers.Context = .{
        .scratch = &scratch,
        .principal = .{ .id = "human-1", .kind = .human_workbench, .caps = caps.presets.human_workbench },
        .lease_manager = &mgr,
        .host_clock = .{ .context = &clk, .nowFn = Clock.read },
    };

    const acq = acquire(&ai1, .{ .ttl_seconds = 30 }).ok;
    try std.testing.expectEqual(@as(u8, 1), acq.active);
    try std.testing.expectEqual(@as(u8, 1), acq.held_by_self);
    try std.testing.expectEqual(@as(u64, 30_000), acq.ttl_remaining_ms);
    try std.testing.expectEqualStrings("ai-1", acq.holder);

    const conflict = acquire(&ai2, .{ .ttl_seconds = 30 });
    try std.testing.expectEqual(proto.app_codes.err_lease_required, @backingInt(conflict.err));

    clk.now += 10 * std.time.ns_per_s;
    const ren = renew(&ai1, .{ .ttl_seconds = 45 }).ok;
    try std.testing.expectEqual(@as(u64, 45_000), ren.ttl_remaining_ms);

    const pre = acquire(&human, .{ .ttl_seconds = 60 }).ok;
    try std.testing.expectEqual(@as(u8, 1), pre.preempted);
    try std.testing.expectEqualStrings("human-1", pre.holder);

    const rel = release(&human, .{}).ok;
    try std.testing.expectEqual(@as(u8, 0), rel.active);
    try std.testing.expectEqual(@as(u8, 0), rel.held_by_self);
}
