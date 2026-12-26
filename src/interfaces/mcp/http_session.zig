//! Mode 3 Hosted Streamable HTTP session pool with bounded sessions,
//! idle TTL reaping, per-session rate limiting, and SSE event replay ring.
const bridge_mod = @import("bridge.zig");
const http_jwt = @import("http_jwt.zig");
const mcp = @import("mcp");
const ra8_board = @import("ra8_board");
const ra8_rpc = @import("ra8_rpc");
const policy = @import("policy.zig");
const rpc_link = @import("rpc_link.zig");
const std = @import("std");

pub const default_max_sessions: usize = 32;
pub const default_session_ttl_ms: u64 = 15 * 60 * 1000;
pub const default_rate_limit_per_min: u32 = 120;
pub const default_sse_ring_capacity: usize = 256;

pub const PoolConfig = struct {
    max_sessions: usize = default_max_sessions,
    session_ttl_ms: u64 = default_session_ttl_ms,
    rate_limit_per_min: u32 = default_rate_limit_per_min,
    sse_ring_capacity: usize = default_sse_ring_capacity,
    prompts_dir: ?[]const u8 = null,
    ram_budget: u64 = rpc_link.default_ram_budget,
    read_only: bool = false,
    initial_elf_bytes: ?[]const u8 = null,
    /// Optional external board/custom-part registration hook (`serveWithRegistry`).
    prepare_ctx: ?*anyopaque = null,
    prepare_fn: ?rpc_link.PrepareFn = null,
    board_registry: ?*const ra8_board.registry.BoardRegistry = null,
    initial_part: ?[]const u8 = null,
    sdhi: ra8_rpc.served_card.Options = .{},
};

pub const SseEvent = struct {
    id: u64,
    data: []u8,
};

pub const HttpSession = struct {
    id: [64]u8,
    principal: []u8,
    bridge: *bridge_mod.Bridge,
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(2),
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    lifecycle: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(mcp.server.LifecycleState.uninitialized)),
    last_active_ms: std.atomic.Value(i64) = std.atomic.Value(i64).init(0),
    rpc_mutex: std.Io.Mutex = .init,
    rate_mutex: std.Io.Mutex = .init,
    rate_window_start_ms: i64 = 0,
    rate_window_count: u32 = 0,
    sse_mutex: std.Io.Mutex = .init,
    sse_cond: std.Io.Condition = .init,
    next_event_id: u64 = 1,
    events: std.ArrayList(SseEvent) = .empty,
    ring_capacity: usize,

    pub fn retain(self: *HttpSession) void {
        _ = self.ref_count.fetchAdd(1, .acq_rel);
    }

    pub fn release(self: *HttpSession, gpa: std.mem.Allocator) void {
        if (self.ref_count.fetchSub(1, .acq_rel) == 1) {
            self.deinit(gpa);
        }
    }

    fn deinit(self: *HttpSession, gpa: std.mem.Allocator) void {
        self.bridge.deinit();
        gpa.free(self.principal);
        for (self.events.items) |ev| {
            gpa.free(ev.data);
        }
        self.events.deinit(gpa);
        gpa.destroy(self);
    }

    pub fn touch(self: *HttpSession, now_ms: i64) void {
        self.last_active_ms.store(now_ms, .release);
    }

    pub fn allowRequest(self: *HttpSession, io: std.Io, now_ms: i64, limit_per_min: u32) bool {
        if (limit_per_min == 0) return true;
        self.rate_mutex.lockUncancelable(io);
        defer self.rate_mutex.unlock(io);
        if (self.rate_window_start_ms == 0 or now_ms - self.rate_window_start_ms >= 60_000) {
            self.rate_window_start_ms = now_ms;
            self.rate_window_count = 1;
            return true;
        }
        if (self.rate_window_count >= limit_per_min) return false;
        self.rate_window_count += 1;
        return true;
    }

    pub fn pushEvent(self: *HttpSession, gpa: std.mem.Allocator, io: std.Io, raw_json: []const u8) !u64 {
        const copy = try gpa.dupe(u8, raw_json);
        errdefer gpa.free(copy);

        self.sse_mutex.lockUncancelable(io);
        defer self.sse_mutex.unlock(io);
        const eid = self.next_event_id;
        self.next_event_id += 1;
        if (self.ring_capacity > 0 and self.events.items.len >= self.ring_capacity) {
            const oldest = self.events.orderedRemove(0);
            gpa.free(oldest.data);
        }
        try self.events.append(gpa, .{ .id = eid, .data = copy });
        self.sse_cond.broadcast(io);
        return eid;
    }

    pub fn drainSubscriptions(self: *HttpSession, gpa: std.mem.Allocator, io: std.Io) void {
        while (self.bridge.subs.pop()) |ev| {
            defer self.bridge.subs.freeEvent(ev);
            const msg = std.fmt.allocPrint(
                gpa,
                "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/resources/updated\",\"params\":{{\"uri\":\"{s}\"}}}}",
                .{ev.uri},
            ) catch continue;
            defer gpa.free(msg);
            _ = self.pushEvent(gpa, io, msg) catch |err| {
                std.log.debug("mcp-http: push subscription event failed: {s}", .{@errorName(err)});
            };
        }
    }

    pub fn close(self: *HttpSession, io: std.Io) void {
        self.bridge.server.cancelSession(&self.id, "session closed");
        self.sse_mutex.lockUncancelable(io);
        defer self.sse_mutex.unlock(io);
        self.closed.store(true, .release);
        self.sse_cond.broadcast(io);
    }
};

pub const LookupResult = union(enum) {
    ok: *HttpSession,
    not_found,
    forbidden,
};

pub const RemoveResult = enum { deleted, not_found, forbidden };

pub const SessionPool = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    config: PoolConfig,
    mutex: std.Io.Mutex = .init,
    sessions: std.ArrayList(*HttpSession) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: PoolConfig) SessionPool {
        return .{ .gpa = gpa, .io = io, .config = config };
    }

    pub fn deinit(self: *SessionPool) void {
        self.closeAll();
        self.sessions.deinit(self.gpa);
    }

    pub fn create(self: *SessionPool, principal: []const u8, caps: policy.Cap) !*HttpSession {
        const now_ms = monotonicMs(self.io);
        self.reapIdle(now_ms);

        self.mutex.lockUncancelable(self.io);
        const at_limit = self.sessions.items.len >= self.config.max_sessions;
        self.mutex.unlock(self.io);
        if (at_limit) return error.SessionLimitReached;

        const sid = try generateSessionId(self.io);
        const br = try bridge_mod.Bridge.init(self.gpa, self.io, .{
            .mode = .loopback,
            .elf_root = null, // Remote HTTP sessions never access arbitrary host paths.
            .prompts_dir = self.config.prompts_dir,
            .ram_budget = self.config.ram_budget,
            .read_only = self.config.read_only,
            .apply_sandbox = false,
            .initial_caps = caps,
            .prepare_ctx = self.config.prepare_ctx,
            .prepare_fn = self.config.prepare_fn,
            .board_registry = self.config.board_registry,
            .initial_part = self.config.initial_part,
            .sdhi = self.config.sdhi,
        });
        errdefer br.deinit();

        if (self.config.initial_elf_bytes) |elf_bytes| {
            try br.link.loadElfBytes(.cpu0, elf_bytes);
        }

        const owned_principal = try self.gpa.dupe(u8, principal);
        errdefer self.gpa.free(owned_principal);

        const s = try self.gpa.create(HttpSession);
        errdefer self.gpa.destroy(s);
        s.* = .{
            .id = sid,
            .principal = owned_principal,
            .bridge = br,
            .ring_capacity = self.config.sse_ring_capacity,
            .last_active_ms = std.atomic.Value(i64).init(now_ms),
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.sessions.items.len >= self.config.max_sessions) {
            return error.SessionLimitReached;
        }
        try self.sessions.append(self.gpa, s);
        return s;
    }

    pub fn findAndRetain(self: *SessionPool, sid: []const u8, principal: []const u8) LookupResult {
        if (sid.len != 64) return .not_found;
        const now_ms = monotonicMs(self.io);
        self.reapIdle(now_ms);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items) |s| {
            if (http_jwt.ctSliceEql(&s.id, sid)) {
                if (!std.mem.eql(u8, s.principal, principal)) return .forbidden;
                s.touch(now_ms);
                s.retain();
                return .{ .ok = s };
            }
        }
        return .not_found;
    }

    pub fn remove(self: *SessionPool, sid: []const u8, principal: []const u8) RemoveResult {
        if (sid.len != 64) return .not_found;
        self.mutex.lockUncancelable(self.io);
        var removed: ?*HttpSession = null;
        var i: usize = 0;
        while (i < self.sessions.items.len) : (i += 1) {
            const s = self.sessions.items[i];
            if (http_jwt.ctSliceEql(&s.id, sid)) {
                if (!std.mem.eql(u8, s.principal, principal)) {
                    self.mutex.unlock(self.io);
                    return .forbidden;
                }
                removed = self.sessions.swapRemove(i);
                break;
            }
        }
        self.mutex.unlock(self.io);

        if (removed) |s| {
            s.close(self.io);
            s.release(self.gpa);
            return .deleted;
        }
        return .not_found;
    }

    pub fn reapIdle(self: *SessionPool, now_ms: i64) void {
        if (self.config.session_ttl_ms == 0) return;
        const ttl: i64 = @intCast(self.config.session_ttl_ms);
        var expired: std.ArrayList(*HttpSession) = .empty;
        defer expired.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const s = self.sessions.items[i];
            if (now_ms - s.last_active_ms.load(.acquire) >= ttl) {
                expired.append(self.gpa, self.sessions.swapRemove(i)) catch break;
            } else {
                i += 1;
            }
        }
        self.mutex.unlock(self.io);

        for (expired.items) |s| {
            s.close(self.io);
            s.release(self.gpa);
        }
    }

    pub fn closeAll(self: *SessionPool) void {
        var to_close: std.ArrayList(*HttpSession) = .empty;
        defer to_close.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);
        while (self.sessions.items.len > 0) {
            to_close.append(self.gpa, self.sessions.pop().?) catch break;
        }
        self.mutex.unlock(self.io);

        for (to_close.items) |s| {
            s.close(self.io);
            s.release(self.gpa);
        }
    }

    pub fn activeCount(self: *SessionPool) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.sessions.items.len;
    }
};

fn generateSessionId(io: std.Io) ![64]u8 {
    var entropy: [32]u8 = undefined;
    try io.randomSecure(&entropy);
    return std.fmt.bytesToHex(entropy, .lower);
}

pub fn monotonicMs(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

test "SessionPool enforces max_sessions, principal ownership, and DELETE cleanup" {
    const gpa = std.testing.allocator;
    var pool = SessionPool.init(gpa, std.testing.io, .{ .max_sessions = 1, .session_ttl_ms = 60_000 });
    defer pool.deinit();

    const s1 = try pool.create("alice", policy.presets.mcp_analyst);
    defer s1.release(gpa);
    try std.testing.expectEqual(@as(usize, 1), pool.activeCount());
    try std.testing.expectError(error.SessionLimitReached, pool.create("bob", policy.presets.mcp_analyst));
    try std.testing.expectEqual(LookupResult.forbidden, pool.findAndRetain(&s1.id, "bob"));
    try std.testing.expectEqual(RemoveResult.forbidden, pool.remove(&s1.id, "bob"));
    try std.testing.expectEqual(RemoveResult.deleted, pool.remove(&s1.id, "alice"));
    try std.testing.expectEqual(@as(usize, 0), pool.activeCount());
}
