//! Mode 3 Hosted Streamable HTTP session pool with bounded sessions,
//! idle TTL reaping, per-session rate limiting, and SSE event replay ring.
const bridge_mod = @import("bridge.zig");
const http_jwt = @import("http_jwt.zig");
const mcp = @import("mcp");
const policy = @import("policy.zig");
const ra8_board = @import("ra8_board");
const ra8_rpc = @import("ra8_rpc");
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
    ring: []SseEvent = &.{},
    ring_head: usize = 0,
    ring_len: usize = 0,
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
        for (0..self.ring_len) |i| {
            const idx = (self.ring_head + i) % self.ring.len;
            gpa.free(self.ring[idx].data);
        }
        if (self.ring.len > 0) gpa.free(self.ring);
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
        if (self.ring.len == 0 and self.ring_capacity > 0) {
            self.ring = try gpa.alloc(SseEvent, self.ring_capacity);
        }
        const eid = self.next_event_id;
        self.next_event_id += 1;
        if (self.ring.len == 0) {
            gpa.free(copy);
            self.sse_cond.broadcast(io);
            return eid;
        }
        if (self.ring_len == self.ring.len) {
            gpa.free(self.ring[self.ring_head].data);
            self.ring[self.ring_head] = .{ .id = eid, .data = copy };
            self.ring_head = (self.ring_head + 1) % self.ring.len;
        } else {
            const tail = (self.ring_head + self.ring_len) % self.ring.len;
            self.ring[tail] = .{ .id = eid, .data = copy };
            self.ring_len += 1;
        }
        self.sse_cond.broadcast(io);
        return eid;
    }

    pub fn hasNewEventLocked(self: *const HttpSession, last_seen: u64) bool {
        if (self.ring_len == 0) return false;
        const newest_idx = (self.ring_head + self.ring_len - 1) % self.ring.len;
        return self.ring[newest_idx].id > last_seen;
    }

    pub fn collectEventsLocked(
        self: *const HttpSession,
        gpa: std.mem.Allocator,
        pending: *std.ArrayList(SseEvent),
        last_seen: *u64,
    ) void {
        for (0..self.ring_len) |i| {
            const ev = self.ring[(self.ring_head + i) % self.ring.len];
            if (ev.id <= last_seen.*) continue;
            const copy = gpa.dupe(u8, ev.data) catch break;
            pending.append(gpa, .{ .id = ev.id, .data = copy }) catch {
                gpa.free(copy);
                break;
            };
            last_seen.* = ev.id;
        }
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
    pending_creates: usize = 0,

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
        if (self.sessions.items.len + self.pending_creates >= self.config.max_sessions) {
            self.mutex.unlock(self.io);
            return error.SessionLimitReached;
        }
        self.pending_creates += 1;
        self.mutex.unlock(self.io);
        var pending_slot = true;
        defer if (pending_slot) {
            self.mutex.lockUncancelable(self.io);
            self.pending_creates -= 1;
            self.mutex.unlock(self.io);
        };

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

        const ring: []SseEvent = if (self.config.sse_ring_capacity > 0)
            try self.gpa.alloc(SseEvent, self.config.sse_ring_capacity)
        else
            &.{};
        errdefer if (ring.len > 0) self.gpa.free(ring);

        const s = try self.gpa.create(HttpSession);
        errdefer self.gpa.destroy(s);
        s.* = .{
            .id = sid,
            .principal = owned_principal,
            .bridge = br,
            .ring = ring,
            .ring_capacity = self.config.sse_ring_capacity,
            .last_active_ms = std.atomic.Value(i64).init(now_ms),
        };

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.pending_creates -= 1;
        pending_slot = false;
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
        while (true) {
            const expired: ?*HttpSession = blk: {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                for (self.sessions.items, 0..) |s, i| {
                    if (now_ms -| s.last_active_ms.load(.acquire) >= ttl) {
                        break :blk self.sessions.swapRemove(i);
                    }
                }
                break :blk null;
            };
            const s = expired orelse break;
            s.close(self.io);
            s.release(self.gpa);
        }
    }

    pub fn closeAll(self: *SessionPool) void {
        self.mutex.lockUncancelable(self.io);
        var to_close = self.sessions;
        self.sessions = .empty;
        self.mutex.unlock(self.io);
        defer to_close.deinit(self.gpa);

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

test "HttpSession O(1) ring buffer wraps cleanly and preserves oldest event on OOM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pool = SessionPool.init(gpa, io, .{
        .max_sessions = 2,
        .session_ttl_ms = 60_000,
        .sse_ring_capacity = 3,
    });
    defer pool.deinit();

    const s = try pool.create("alice", policy.presets.mcp_analyst);
    defer s.release(gpa);

    try std.testing.expectEqual(@as(u64, 1), try s.pushEvent(gpa, io, "{\"n\":1}"));
    try std.testing.expectEqual(@as(u64, 2), try s.pushEvent(gpa, io, "{\"n\":2}"));
    try std.testing.expectEqual(@as(u64, 3), try s.pushEvent(gpa, io, "{\"n\":3}"));
    try std.testing.expectEqual(@as(u64, 4), try s.pushEvent(gpa, io, "{\"n\":4}"));
    try std.testing.expectEqual(@as(u64, 5), try s.pushEvent(gpa, io, "{\"n\":5}"));

    // Simulate OOM on pushEvent: oldest event (id=3) and next_event_id (6) must stay intact.
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, s.pushEvent(failing.allocator(), io, "{\"n\":6}"));
    try std.testing.expectEqual(@as(u64, 6), s.next_event_id);

    var pending: std.ArrayList(SseEvent) = .empty;
    defer {
        for (pending.items) |ev| {
            gpa.free(ev.data);
        }
        pending.deinit(gpa);
    }
    var last_seen: u64 = 0;
    s.sse_mutex.lockUncancelable(io);
    try std.testing.expect(s.hasNewEventLocked(0));
    try std.testing.expect(!s.hasNewEventLocked(5));
    s.collectEventsLocked(gpa, &pending, &last_seen);
    s.sse_mutex.unlock(io);

    try std.testing.expectEqual(@as(usize, 3), pending.items.len);
    try std.testing.expectEqual(@as(u64, 3), pending.items[0].id);
    try std.testing.expectEqualStrings("{\"n\":3}", pending.items[0].data);
    try std.testing.expectEqual(@as(u64, 4), pending.items[1].id);
    try std.testing.expectEqual(@as(u64, 5), pending.items[2].id);
    try std.testing.expectEqual(@as(u64, 5), last_seen);
}

test "SessionPool reapIdle and closeAll release sessions without allocations" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var pool = SessionPool.init(gpa, io, .{ .max_sessions = 2, .session_ttl_ms = 10 });
    defer pool.deinit();

    const s1 = try pool.create("alice", policy.presets.mcp_analyst);
    defer s1.release(gpa);
    const s2 = try pool.create("bob", policy.presets.mcp_analyst);
    defer s2.release(gpa);

    s1.touch(100);
    s2.touch(500);
    pool.reapIdle(150);
    try std.testing.expectEqual(@as(usize, 1), pool.activeCount());
    try std.testing.expect(s1.closed.load(.acquire));
    try std.testing.expect(!s2.closed.load(.acquire));

    pool.closeAll();
    try std.testing.expectEqual(@as(usize, 0), pool.activeCount());
    try std.testing.expect(s2.closed.load(.acquire));
}
