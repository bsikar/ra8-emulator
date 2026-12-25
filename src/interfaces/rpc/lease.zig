//! Human-Always-Wins live Write Lease manager with automatic rollback of AI-installed
//! breakpoints, watchpoints, and faults on release/preempt/expiry/disconnect (RA8EMU-1504).
const std = @import("std");

const caps = @import("session/capabilities.zig");

pub const default_ttl_ns: i96 = 60 * std.time.ns_per_s;
pub const default_idle_ns: i96 = 30 * std.time.ns_per_s;
pub const max_holder_id: usize = 128;
pub const max_tracked_points: usize = 64;
pub const max_tracked_faults: usize = 32;

pub const LeaseError = error{
    Forbidden,
    LeaseHeldByOther,
    LeaseNotHeld,
    InvalidDuration,
    HolderIdTooLong,
};

pub const RevokeReason = enum {
    released,
    expired_ttl,
    expired_idle,
    preempted_by_human,
    disconnected,
};

pub const LeaseEvent = struct {
    reason: RevokeReason,
    previous_holder: []const u8,
    preempted_by: ?[]const u8 = null,
    rolled_back_breakpoints: usize = 0,
    rolled_back_watchpoints: usize = 0,
    rolled_back_faults: usize = 0,
};

pub const TrackedPoint = struct {
    core: u8,
    id: u32,
};

pub const RollbackItems = struct {
    breakpoints: []const TrackedPoint,
    watchpoints: []const TrackedPoint,
    fault_ids: []const u32,
};

pub const RollbackHook = struct {
    context: *anyopaque,
    rollbackFn: *const fn (*anyopaque, RollbackItems) void,
};

pub const NotifyHook = struct {
    context: *anyopaque,
    notifyFn: *const fn (*anyopaque, LeaseEvent) void,
};

pub const Status = struct {
    active: bool,
    holder: []const u8,
    kind: caps.PrincipalKind,
    expires_ns: i96,
    idle_deadline_ns: i96,
    cleanup_on_release: bool,
};

/// Single live writer lease coordinator enforcing Human-Always-Wins preemption.
pub const Manager = struct {
    active: bool = false,
    holder_buf: [max_holder_id]u8 = @splat(0),
    holder_len: usize = 0,
    holder_kind: caps.PrincipalKind = .human_workbench,
    acquired_ns: i96 = 0,
    last_activity_ns: i96 = 0,
    expires_ns: i96 = 0,
    idle_timeout_ns: i96 = default_idle_ns,
    cleanup_on_release: bool = true,

    breakpoints: [max_tracked_points]TrackedPoint = undefined,
    breakpoint_count: usize = 0,
    watchpoints: [max_tracked_points]TrackedPoint = undefined,
    watchpoint_count: usize = 0,
    fault_ids: [max_tracked_faults]u32 = undefined,
    fault_count: usize = 0,

    rollback_hook: ?RollbackHook = null,
    notify_hook: ?NotifyHook = null,
    session_event_hook: ?NotifyHook = null,

    pub fn holderId(self: *const Manager) []const u8 {
        return self.holder_buf[0..self.holder_len];
    }

    pub fn status(self: *Manager, now_ns: i96) Status {
        _ = self.expireIfNeeded(now_ns);
        return .{
            .active = self.active,
            .holder = self.holderId(),
            .kind = self.holder_kind,
            .expires_ns = self.expires_ns,
            .idle_deadline_ns = self.last_activity_ns + self.idle_timeout_ns,
            .cleanup_on_release = self.cleanup_on_release,
        };
    }

    /// Acquire the single live Write Lease. Humans (`lease_preempt`) immediately preempt AI.
    pub fn acquire(
        self: *Manager,
        principal: caps.Principal,
        now_ns: i96,
        ttl_opt: ?i96,
        idle_opt: ?i96,
        cleanup_on_release: bool,
    ) LeaseError!void {
        const eff = principal.effectiveCaps();
        if (!eff.lease_request and !eff.lease_preempt) return error.Forbidden;
        if (principal.id.len == 0 or principal.id.len > max_holder_id) return error.HolderIdTooLong;
        const ttl = ttl_opt orelse default_ttl_ns;
        const idle = idle_opt orelse default_idle_ns;
        if (ttl <= 0 or idle <= 0) return error.InvalidDuration;

        _ = self.expireIfNeeded(now_ns);
        if (self.active and !std.mem.eql(u8, self.holderId(), principal.id)) {
            if (eff.lease_preempt and self.holder_kind != .human_workbench) {
                self.revoke(.preempted_by_human, principal.id);
            } else {
                return error.LeaseHeldByOther;
            }
        }
        if (!self.active) self.clearTracked();
        @memcpy(self.holder_buf[0..principal.id.len], principal.id);
        self.holder_len = principal.id.len;
        self.holder_kind = principal.kind;
        self.acquired_ns = now_ns;
        self.last_activity_ns = now_ns;
        self.expires_ns = now_ns + ttl;
        self.idle_timeout_ns = idle;
        self.cleanup_on_release = if (principal.kind.isMcp()) true else cleanup_on_release;
        self.active = true;
    }

    /// Renew an active lease owned by `principal_id`.
    pub fn renew(self: *Manager, principal_id: []const u8, now_ns: i96, ttl_opt: ?i96) LeaseError!void {
        if (self.expireIfNeeded(now_ns)) return error.LeaseNotHeld;
        if (!self.active or !std.mem.eql(u8, self.holderId(), principal_id)) return error.LeaseNotHeld;
        const ttl = ttl_opt orelse default_ttl_ns;
        if (ttl <= 0) return error.InvalidDuration;
        self.last_activity_ns = now_ns;
        self.expires_ns = now_ns + ttl;
    }

    /// Release an active lease owned by `principal_id` and run cleanup rollback if enabled.
    pub fn release(self: *Manager, principal_id: []const u8, now_ns: i96) LeaseError!void {
        if (self.expireIfNeeded(now_ns)) return error.LeaseNotHeld;
        if (!self.active or !std.mem.eql(u8, self.holderId(), principal_id)) return error.LeaseNotHeld;
        self.revoke(.released, null);
    }

    /// Disconnect handler: immediately releases & rolls back if `principal_id` holds the lease.
    pub fn disconnect(self: *Manager, principal_id: []const u8) void {
        if (self.active and std.mem.eql(u8, self.holderId(), principal_id)) {
            self.revoke(.disconnected, null);
        }
    }

    /// Returns true if `principal_id` currently holds a live unexpired lease, touching activity.
    pub fn holdsLease(self: *Manager, principal_id: []const u8, now_ns: i96) bool {
        if (self.expireIfNeeded(now_ns)) return false;
        if (!self.active or !std.mem.eql(u8, self.holderId(), principal_id)) return false;
        self.last_activity_ns = now_ns;
        return true;
    }

    /// Human-Always-Wins: immediately preempts any active AI lease, rolls back AI state,
    /// emits `notifications/ra8/lease_revoked` + `Topic.session`, and lets human write proceed.
    pub fn preemptForHuman(self: *Manager, human_id: []const u8, now_ns: i96) bool {
        _ = self.expireIfNeeded(now_ns);
        if (!self.active or self.holder_kind == .human_workbench) return false;
        self.revoke(.preempted_by_human, human_id);
        return true;
    }

    pub fn recordBreakpoint(self: *Manager, core: u8, id: u32) void {
        if (!self.active or self.breakpoint_count >= max_tracked_points) return;
        self.breakpoints[self.breakpoint_count] = .{ .core = core, .id = id };
        self.breakpoint_count += 1;
    }

    pub fn recordWatchpoint(self: *Manager, core: u8, id: u32) void {
        if (!self.active or self.watchpoint_count >= max_tracked_points) return;
        self.watchpoints[self.watchpoint_count] = .{ .core = core, .id = id };
        self.watchpoint_count += 1;
    }

    pub fn recordFault(self: *Manager, fault_id: u32) void {
        if (!self.active or self.fault_count >= max_tracked_faults) return;
        self.fault_ids[self.fault_count] = fault_id;
        self.fault_count += 1;
    }

    pub fn expireIfNeeded(self: *Manager, now_ns: i96) bool {
        if (!self.active) return false;
        if (now_ns >= self.expires_ns) {
            self.revoke(.expired_ttl, null);
            return true;
        }
        if (now_ns - self.last_activity_ns >= self.idle_timeout_ns) {
            self.revoke(.expired_idle, null);
            return true;
        }
        return false;
    }

    fn revoke(self: *Manager, reason: RevokeReason, preempted_by: ?[]const u8) void {
        var prev_buf: [max_holder_id]u8 = @splat(0);
        const prev_len = self.holder_len;
        @memcpy(prev_buf[0..prev_len], self.holder_buf[0..prev_len]);
        var event: LeaseEvent = .{
            .reason = reason,
            .previous_holder = prev_buf[0..prev_len],
            .preempted_by = preempted_by,
        };
        if (self.cleanup_on_release) {
            event.rolled_back_breakpoints = self.breakpoint_count;
            event.rolled_back_watchpoints = self.watchpoint_count;
            event.rolled_back_faults = self.fault_count;
            if (self.rollback_hook) |hook| {
                hook.rollbackFn(hook.context, .{
                    .breakpoints = self.breakpoints[0..self.breakpoint_count],
                    .watchpoints = self.watchpoints[0..self.watchpoint_count],
                    .fault_ids = self.fault_ids[0..self.fault_count],
                });
            }
        }
        self.active = false;
        self.holder_len = 0;
        self.clearTracked();
        if (self.notify_hook) |hook| hook.notifyFn(hook.context, event);
        if (self.session_event_hook) |hook| hook.notifyFn(hook.context, event);
    }

    fn clearTracked(self: *Manager) void {
        self.breakpoint_count = 0;
        self.watchpoint_count = 0;
        self.fault_count = 0;
    }
};

test "Human-Always-Wins preempts AI lease, rolls back AI points/faults, and emits notifications" {
    const Recorder = struct {
        rolled_bps: usize = 0,
        rolled_wps: usize = 0,
        rolled_faults: usize = 0,
        mcp_notified: usize = 0,
        session_notified: usize = 0,
        last_reason: ?RevokeReason = null,

        fn onRollback(ctx: *anyopaque, items: RollbackItems) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.rolled_bps += items.breakpoints.len;
            self.rolled_wps += items.watchpoints.len;
            self.rolled_faults += items.fault_ids.len;
        }
        fn onMcpNotify(ctx: *anyopaque, ev: LeaseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mcp_notified += 1;
            self.last_reason = ev.reason;
        }
        fn onSessionNotify(ctx: *anyopaque, _: LeaseEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.session_notified += 1;
        }
    };
    var rec: Recorder = .{};
    var mgr: Manager = .{
        .rollback_hook = .{ .context = &rec, .rollbackFn = Recorder.onRollback },
        .notify_hook = .{ .context = &rec, .notifyFn = Recorder.onMcpNotify },
        .session_event_hook = .{ .context = &rec, .notifyFn = Recorder.onSessionNotify },
    };

    const ai: caps.Principal = .{
        .id = "mcp-agent-1",
        .kind = .mcp_live_debugger,
        .caps = caps.presets.mcp_live_debugger,
        .is_mcp = true,
    };
    const ai2: caps.Principal = .{
        .id = "mcp-agent-2",
        .kind = .mcp_live_debugger,
        .caps = caps.presets.mcp_live_debugger,
        .is_mcp = true,
    };
    const t0: i96 = 1_000_000_000;
    try mgr.acquire(ai, t0, null, null, true);
    try std.testing.expect(mgr.holdsLease("mcp-agent-1", t0 + 1_000));
    try std.testing.expectError(error.LeaseHeldByOther, mgr.acquire(ai2, t0 + 2_000, null, null, true));

    mgr.recordBreakpoint(0, 7);
    mgr.recordWatchpoint(0, 3);
    mgr.recordFault(99);

    try std.testing.expect(mgr.preemptForHuman("human-1", t0 + 5_000));
    try std.testing.expect(!mgr.holdsLease("mcp-agent-1", t0 + 6_000));
    try std.testing.expectEqual(@as(usize, 1), rec.rolled_bps);
    try std.testing.expectEqual(@as(usize, 1), rec.rolled_wps);
    try std.testing.expectEqual(@as(usize, 1), rec.rolled_faults);
    try std.testing.expectEqual(@as(usize, 1), rec.mcp_notified);
    try std.testing.expectEqual(@as(usize, 1), rec.session_notified);
    try std.testing.expectEqual(@as(?RevokeReason, .preempted_by_human), rec.last_reason);
}

test "AI lease auto-expires after 30s idle or 60s TTL and rolls back" {
    var mgr: Manager = .{};
    const ai: caps.Principal = .{
        .id = "ai-1",
        .kind = .mcp_live_debugger,
        .caps = caps.presets.mcp_live_debugger,
        .is_mcp = true,
    };
    const t0: i96 = 10_000_000_000;
    try mgr.acquire(ai, t0, null, null, true);
    try std.testing.expect(mgr.holdsLease("ai-1", t0 + 20 * std.time.ns_per_s));
    try std.testing.expect(!mgr.holdsLease("ai-1", t0 + 51 * std.time.ns_per_s));

    try mgr.acquire(ai, t0 + 60 * std.time.ns_per_s, null, null, true);
    try std.testing.expect(mgr.holdsLease("ai-1", t0 + 80 * std.time.ns_per_s));
    try std.testing.expect(mgr.holdsLease("ai-1", t0 + 100 * std.time.ns_per_s));
    try std.testing.expect(!mgr.holdsLease("ai-1", t0 + 120 * std.time.ns_per_s));
}
