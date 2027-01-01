//! Multiplexed serve loop: credential-gated Controller + partitioned 2 human + 16 AI/observer
//! slots + 5s pre-auth handshake deadline + per-IP auth backoff + WS Keepalive (RA8EMU-1503).
const builtin = @import("builtin");
const std = @import("std");

const auth_policy_mod = @import("ra8_rpc").auth_policy;
const auth_rate = @import("auth_rate.zig");
const Connection = @import("ra8_rpc").ws_transport.Connection;
const loop = @import("loop.zig");
const mux_slots = @import("mux_slots.zig");
const observer_ctx = @import("observer_ctx.zig");
const proto = @import("ra8_rpc").session.rpc;
const rpc = @import("ra8_rpc_wire");
const served = @import("ra8_rpc").session.server;
const sock_ready = @import("ra8_host").sock.ready;
const ws_handshake = @import("ra8_rpc").ws_handshake;
const ws_tickets = @import("ra8_rpc").ws_tickets;

/// Permanently reserved slots for `human_workbench` connections.
pub const human_slots: usize = 2;
/// General / AI / observer peer slots.
pub const observer_slots: usize = 16;
pub const max_peers: usize = human_slots + observer_slots;
pub const default_handshake_deadline_ns: i96 = 5 * std.time.ns_per_s;
pub const default_max_handshakes_per_ip: usize = 4;

const ping_interval_ns: i96 = 15 * std.time.ns_per_s;
const pong_stale_ns: i96 = 45 * std.time.ns_per_s;
const idle_sleep_ms: u32 = 10;

pub const Options = struct {
    auth_token: ?[]const u8 = null,
    auth_policy: ?*const auth_policy_mod.PolicyFile = null,
    allow_hosts: []const []const u8 = &.{},
    read_only: bool = false,
    handshake_deadline_ns: i96 = default_handshake_deadline_ns,
    max_handshakes_per_ip: usize = default_max_handshakes_per_ip,
};

pub const ServerHandle = mux_slots.ServerHandle;

const PeerPhase = enum { handshake, ready };

const Peer = struct {
    active: bool = false,
    phase: PeerPhase = .handshake,
    reserved_human_only: bool = false,
    is_controller: bool = false,
    is_unix: bool = false,
    peer_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) },
    conn: Connection = undefined,
    host: ?*served.Host = null,
    ctx: served.Context = undefined,
    obs_rx: ?[]u8 = null,
    fd: std.posix.fd_t = undefined,
    link: loop.Link = .socket,
    accepted_ns: i96 = 0,
    last_ping_ns: i96 = 0,
};

const MuxState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    active: *served.Context,
    buffers: loop.Buffers,
    auth_token: ?[]const u8,
    auth_policy: ?*const auth_policy_mod.PolicyFile = null,
    policy: ws_handshake.Policy = .{},
    read_only: bool = false,
    handshake_deadline_ns: i96 = default_handshake_deadline_ns,
    max_handshakes_per_ip: usize = default_max_handshakes_per_ip,
    is_unix: bool,
    tickets: ws_tickets.Store = .{},
    auth_limiter: auth_rate.Limiter = .{},
    peers: [max_peers]Peer = @splat(.{}),

    fn controllerIndex(self: *const MuxState) ?usize {
        for (&self.peers, 0..) |*peer, i| {
            if (peer.active and peer.phase == .ready and peer.is_controller) return i;
        }
        return null;
    }

    fn fanoutTransport(self: *MuxState) rpc.Transport {
        return .{ .ctx = self, .vtable = &fanout_vtable };
    }

    fn broadcastEvent(self: *MuxState, bytes: []const u8) void {
        if (bytes.len < 6 or std.mem.readInt(u16, bytes[4..6], .little) != 4) return;
        for (&self.peers, 0..) |*peer, i| {
            if (!peer.active or peer.phase != .ready or peer.is_controller) continue;
            if ((peer.host orelse continue).server.peer_caps == null) continue;
            peer.conn.transport().send(bytes) catch |err| {
                std.log.debug("serve: dropping stalled observer: {s}", .{@errorName(err)});
                self.dropPeer(i);
            };
        }
    }

    fn dropPeer(self: *MuxState, idx: usize) void {
        const peer = &self.peers[idx];
        if (!peer.active) return;
        const was_ctrl = peer.phase == .ready and peer.is_controller;
        if (was_ctrl) {
            self.active.session_change_pending = false;
            observer_ctx.applyControllerPrincipal(self.active, null);
            if (self.active.custodian) |bridge| bridge.noteControllerDisconnected();
        }
        if (peer.host) |h| {
            if (peer.phase == .ready) h.deinit();
            self.allocator.destroy(h);
        }
        if (peer.obs_rx) |buf| self.allocator.free(buf);
        peer.conn.close();
        peer.* = .{};
    }

    fn acceptAvailable(self: *MuxState, server: ServerHandle) !void {
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        for (0..max_peers) |_| {
            if (!try server.ready(self.io, 0)) return;
            const stream = server.accept(self.io) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            self.attachStreamAt(stream, now);
        }
    }

    fn attachStreamAt(self: *MuxState, stream: std.Io.net.Stream, now: i96) void {
        self.expireStalledHandshakes(now);
        if (!self.is_unix and self.auth_limiter.isBanned(stream.socket.address, now)) {
            self.rejectStream(stream, ws_handshake.too_many_requests_response);
            return;
        }
        if (self.controllerIndex()) |ctrl_idx| {
            const ctrl = &self.peers[ctrl_idx];
            if (loop.closedNow(self.io, ctrl.fd, ctrl.link) catch true) self.dropPeer(ctrl_idx);
        }
        if (!self.is_unix) self.enforcePerIpHandshakeCap(stream.socket.address);
        const pick = self.pickSlotOrEvictHandshake() orelse {
            self.rejectStream(stream, ws_handshake.service_unavailable_response);
            return;
        };
        const peer = &self.peers[pick.idx];
        peer.* = .{
            .active = true,
            .phase = .handshake,
            .reserved_human_only = pick.reserved_human,
            .is_controller = false,
            .is_unix = self.is_unix,
            .peer_addr = stream.socket.address,
            .fd = stream.socket.handle,
            .link = if (self.is_unix and builtin.os.tag == .windows) .unix_socket else .socket,
            .conn = if (self.is_unix) Connection.fromUnix(self.io, stream) else Connection.init(self.io, stream),
            .accepted_ns = now,
            .last_ping_ns = now,
        };
        peer.conn.expected_token = self.auth_token;
        peer.conn.auth_policy = self.auth_policy;
        peer.conn.policy = self.policy;
        peer.conn.tickets = &self.tickets;
    }

    fn rejectStream(self: *MuxState, stream: std.Io.net.Stream, http_resp: []const u8) void {
        var tmp = if (self.is_unix) Connection.fromUnix(self.io, stream) else Connection.init(self.io, stream);
        tmp.sendRawHttp(http_resp);
        tmp.close();
    }

    fn enforcePerIpHandshakeCap(self: *MuxState, addr: std.Io.net.IpAddress) void {
        if (mux_slots.findPerIpEviction(&self.peers, addr, self.max_handshakes_per_ip)) |idx| {
            self.dropPeer(idx);
        }
    }

    fn pickSlotOrEvictHandshake(self: *MuxState) ?mux_slots.SlotPick {
        return switch (mux_slots.pickSlotOrEviction(&self.peers, human_slots)) {
            .free => |p| p,
            .evict => |idx| blk: {
                self.dropPeer(idx);
                break :blk .{ .idx = idx, .reserved_human = idx < human_slots };
            },
            .full => null,
        };
    }

    fn dropStalledHandshake(self: *MuxState, peer: *const Peer, idx: usize, now: i96) void {
        if (!peer.is_unix) self.auth_limiter.recordFailure(peer.peer_addr, now);
        self.dropPeer(idx);
    }

    fn expireStalledHandshakes(self: *MuxState, now: i96) void {
        for (&self.peers, 0..) |*peer, i| {
            if (!peer.active or peer.phase != .handshake) continue;
            if (now - peer.accepted_ns >= self.handshake_deadline_ns) self.dropStalledHandshake(peer, i, now);
        }
    }

    fn initPeerHost(self: *MuxState, peer: *Peer, controller: bool) !void {
        const rx = if (controller) self.buffers.rx else try self.allocator.alloc(u8, served.Server.Env.max_frame);
        if (!controller) peer.obs_rx = rx;
        const h = try self.allocator.create(served.Host);
        peer.is_controller = controller;
        peer.host = h;
        const p = peer.conn.authenticated_principal;
        if (controller) {
            self.active.read_only = self.read_only;
            observer_ctx.applyControllerPrincipal(self.active, p);
            h.initInPlace(self.fanoutTransport(), rx, self.active);
        } else {
            peer.ctx = observer_ctx.cloneWithPrincipal(self.active, p);
            h.initInPlace(peer.conn.transport(), rx, &peer.ctx);
        }
    }

    fn syncObserverContexts(self: *MuxState) void {
        for (&self.peers) |*peer| {
            if (!peer.active or peer.phase != .ready or peer.is_controller) continue;
            observer_ctx.sync(&peer.ctx, self.active);
        }
    }

    fn pollAll(self: *MuxState) bool {
        return self.pollAllAt(std.Io.Clock.awake.now(self.io).nanoseconds);
    }

    fn pollAllAt(self: *MuxState, now: i96) bool {
        var did_work = false;
        if (now > 0) _ = self.active.chunks.expireIfIdle(@intCast(now));
        for (&self.peers, 0..) |*peer, i| {
            if (!peer.active) continue;
            if (peer.phase == .handshake) {
                if (self.pollHandshakePeer(peer, i, now)) did_work = true;
                continue;
            }
            if (self.pollReadyPeer(peer, i, now)) did_work = true;
        }
        self.updateCustodianLiveness(now);
        return did_work;
    }

    fn pollHandshakePeer(self: *MuxState, peer: *Peer, idx: usize, now: i96) bool {
        if (now - peer.accepted_ns >= self.handshake_deadline_ns) {
            self.dropStalledHandshake(peer, idx, now);
            return true;
        }
        const done = peer.conn.pollDetect() catch |err| {
            if (peer.conn.auth_failed and !peer.is_unix) {
                self.auth_limiter.recordFailure(peer.peer_addr, now);
            }
            if (!peer.conn.ticket_issued) {
                std.log.debug("serve: pre-auth peer dropped: {s}", .{@errorName(err)});
            }
            self.dropPeer(idx);
            return true;
        };
        if (done) return self.promoteAfterDetect(peer, idx);
        if (loop.closedNow(self.io, peer.fd, peer.link) catch true) {
            self.dropPeer(idx);
            return true;
        }
        return false;
    }

    fn promoteAfterDetect(self: *MuxState, peer: *Peer, idx: usize) bool {
        if (!peer.is_unix) self.auth_limiter.recordSuccess(peer.peer_addr);
        const can_control = !self.read_only and
            peer.conn.granted_role == .controller and
            !peer.conn.wants_observer;
        if (peer.reserved_human_only and !can_control) {
            self.dropPeer(idx);
            return true;
        }
        self.initPeerHost(peer, can_control and self.controllerIndex() == null) catch {
            self.dropPeer(idx);
            return true;
        };
        peer.phase = .ready;
        return true;
    }

    fn pollReadyPeer(self: *MuxState, peer: *Peer, idx: usize, now: i96) bool {
        if (!peer.is_controller and now > 0) _ = peer.ctx.chunks.expireIfIdle(@intCast(now));
        self.syncObserverContexts();
        const polled = (peer.host orelse return false).poll(self.buffers.tx) catch |err| {
            std.log.debug("serve: peer closed: {s}", .{@errorName(err)});
            self.dropPeer(idx);
            return false;
        };
        if (polled != .idle) return true;
        if (loop.closedNow(self.io, peer.fd, peer.link) catch true) {
            self.dropPeer(idx);
            return false;
        }
        self.maybePingPeer(peer, idx, now);
        return false;
    }

    fn maybePingPeer(self: *MuxState, peer: *Peer, idx: usize, now: i96) void {
        if (peer.conn.state != .websocket) return;
        if (now - peer.last_ping_ns < ping_interval_ns) return;
        peer.last_ping_ns = now;
        peer.conn.sendPing("ra8") catch |err| {
            std.log.debug("serve: ws ping failed: {s}", .{@errorName(err)});
            self.dropPeer(idx);
        };
    }

    fn updateCustodianLiveness(self: *MuxState, now: i96) void {
        const bridge = self.active.custodian orelse return;
        const ctrl_idx = self.controllerIndex() orelse {
            bridge.noteControllerDisconnected();
            return;
        };
        const ctrl = &self.peers[ctrl_idx];
        const fresh = ctrl.conn.state != .websocket or (now - ctrl.conn.last_pong_ns <= pong_stale_ns);
        bridge.noteControllerAlive(fresh);
    }

    fn closeAll(self: *MuxState) void {
        for (0..max_peers) |i| {
            self.dropPeer(i);
        }
    }
};

const fanout_vtable: rpc.Transport.VTable = .{
    .send = fanoutSend,
    .receive = fanoutReceive,
    .poll = fanoutPoll,
};

fn fanoutSend(ctx: *anyopaque, bytes: []const u8) rpc.Transport.Error!void {
    const state: *MuxState = @ptrCast(@alignCast(ctx));
    const ctrl_idx = state.controllerIndex() orelse return error.LinkDown;
    try state.peers[ctrl_idx].conn.transport().send(bytes);
    state.broadcastEvent(bytes);
}

fn fanoutReceive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
    const state: *MuxState = @ptrCast(@alignCast(ctx));
    const ctrl_idx = state.controllerIndex() orelse return error.LinkDown;
    return state.peers[ctrl_idx].conn.transport().receive(into);
}

fn fanoutPoll(ctx: *anyopaque) usize {
    const state: *MuxState = @ptrCast(@alignCast(ctx));
    const ctrl_idx = state.controllerIndex() orelse return 0;
    return state.peers[ctrl_idx].conn.transport().poll();
}

pub fn serve(
    allocator: std.mem.Allocator,
    io: std.Io,
    server: ServerHandle,
    is_unix: bool,
    active: *served.Context,
    buffers: loop.Buffers,
    opts: Options,
    commitFn: *const fn (*served.Context) anyerror!void,
) !void {
    const state = try allocator.create(MuxState);
    defer {
        state.closeAll();
        allocator.destroy(state);
    }
    state.* = .{
        .allocator = allocator,
        .io = io,
        .active = active,
        .buffers = buffers,
        .auth_token = opts.auth_token,
        .auth_policy = opts.auth_policy,
        .policy = .{ .allow_hosts = opts.allow_hosts },
        .read_only = opts.read_only,
        .handshake_deadline_ns = opts.handshake_deadline_ns,
        .max_handshakes_per_ip = opts.max_handshakes_per_ip,
        .is_unix = is_unix,
    };
    while (!loop.stopping.load(.acquire)) {
        try buffers.pump(active);
        try commitFn(active);
        const worked = state.pollAll();
        try state.acceptAvailable(server);
        if (worked) continue;
        if (try server.ready(io, @intCast(idle_sleep_ms))) continue;
        if (active.worker) |w| {
            if (w.isActive()) continue;
        }
    }
}

test "mux kills first-peer-wins and prevents 16 stalled sockets from blocking human_workbench" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const rx_buf = try std.testing.allocator.alloc(u8, served.Server.Env.max_frame);
    defer std.testing.allocator.free(rx_buf);
    var tx_buf: [4096]u8 = undefined;
    var active: served.Context = .{ .scratch = &.{}, .gpa = std.testing.allocator };
    const state = try std.testing.allocator.create(MuxState);
    defer {
        state.closeAll();
        std.testing.allocator.destroy(state);
    }
    state.* = .{
        .allocator = std.testing.allocator,
        .io = io,
        .active = &active,
        .buffers = .{ .rx = rx_buf, .tx = &tx_buf },
        .auth_token = "human-secret",
        .max_handshakes_per_ip = observer_slots,
        .is_unix = false,
    };

    const t0: i96 = 10_000_000_000;
    var stalled: [observer_slots]Connection = undefined;
    var opened: usize = 0;
    defer for (0..opened) |i| {
        stalled[i].close();
    };

    // 16 stalled unauthenticated TCP sockets fill the observer pool without claiming controller.
    for (0..observer_slots) |i| {
        stalled[i] = try Connection.tcp(io, listener.socket.address);
        opened += 1;
        try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
        state.attachStreamAt(try listener.accept(io), t0);
    }
    try std.testing.expect(state.controllerIndex() == null);
    try std.testing.expectEqual(@as(usize, observer_slots), activePeerCount(state));

    // 17th connection (human_workbench) lands in reserved human slot and becomes controller!
    var human = try Connection.tcp(io, listener.socket.address);
    defer human.close();
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    state.attachStreamAt(try listener.accept(io), t0 + std.time.ns_per_s);

    const upgrade =
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Authorization: Bearer human-secret\r\n\r\n";
    try sock_ready.sendAll(io, human.stream.socket.handle, upgrade, 1000);
    try std.testing.expect(state.pollAllAt(t0 + std.time.ns_per_s));
    try std.testing.expect(state.controllerIndex() != null);

    var reply: [256]u8 = undefined;
    try std.testing.expect((try sock_ready.wait(io, human.stream.socket.handle, 1000)).any());
    var vec = [_][]u8{&reply};
    const got = try human.stream.readWithControl(io, &vec, &.{});
    try std.testing.expect(std.mem.startsWith(u8, reply[0..got.data_len], "HTTP/1.1 101 Switching Protocols\r\n"));

    // After 5s handshake deadline, all 16 stalled unauthenticated sockets drop; human stays alive.
    _ = state.pollAllAt(t0 + default_handshake_deadline_ns);
    try std.testing.expect(state.controllerIndex() != null);
    try std.testing.expectEqual(@as(usize, 1), activePeerCount(state));
}

test "mux enforces per-IP auth failure backoff returning 429 after 10 bad tokens" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const rx_buf = try std.testing.allocator.alloc(u8, served.Server.Env.max_frame);
    defer std.testing.allocator.free(rx_buf);
    var tx_buf: [4096]u8 = undefined;
    var active: served.Context = .{ .scratch = &.{}, .gpa = std.testing.allocator };
    const state = try std.testing.allocator.create(MuxState);
    defer {
        state.closeAll();
        std.testing.allocator.destroy(state);
    }
    state.* = .{
        .allocator = std.testing.allocator,
        .io = io,
        .active = &active,
        .buffers = .{ .rx = rx_buf, .tx = &tx_buf },
        .auth_token = "real-secret",
        .is_unix = false,
    };

    const t0: i96 = 20_000_000_000;
    const bad_req =
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Authorization: Bearer wrong\r\n\r\n";

    for (0..auth_rate.max_failures) |_| {
        var client = try Connection.tcp(io, listener.socket.address);
        defer client.close();
        try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
        state.attachStreamAt(try listener.accept(io), t0);
        try sock_ready.sendAll(io, client.stream.socket.handle, bad_req, 1000);
        _ = state.pollAllAt(t0);
    }

    // 11th connection from same IP is immediately banned with HTTP 429.
    var banned_client = try Connection.tcp(io, listener.socket.address);
    defer banned_client.close();
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    state.attachStreamAt(try listener.accept(io), t0 + std.time.ns_per_s);
    try std.testing.expect((try sock_ready.wait(io, banned_client.stream.socket.handle, 1000)).any());
    var reply: [256]u8 = undefined;
    var vec = [_][]u8{&reply};
    const got = try banned_client.stream.readWithControl(io, &vec, &.{});
    try std.testing.expect(std.mem.startsWith(u8, reply[0..got.data_len], "HTTP/1.1 429 Too Many Requests\r\n"));
}

test "mux demotes ?role=observer to attenuation and blocks observer-ticket escalation" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const rx_buf = try std.testing.allocator.alloc(u8, served.Server.Env.max_frame);
    defer std.testing.allocator.free(rx_buf);
    var tx_buf: [4096]u8 = undefined;
    var active: served.Context = .{ .scratch = &.{}, .gpa = std.testing.allocator };
    const state = try std.testing.allocator.create(MuxState);
    defer {
        state.closeAll();
        std.testing.allocator.destroy(state);
    }
    state.* = .{
        .allocator = std.testing.allocator,
        .io = io,
        .active = &active,
        .buffers = .{ .rx = rx_buf, .tx = &tx_buf },
        .auth_token = "ctrl-tok",
        .is_unix = false,
    };

    const t0 = std.Io.Clock.awake.now(io).nanoseconds;
    // Observer-scoped ticket cannot escalate even when connecting first without ?role=observer.
    const obs_ticket = state.tickets.issue(io, .observer, t0);
    var obs_client = try Connection.tcp(io, listener.socket.address);
    defer obs_client.close();
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    state.attachStreamAt(try listener.accept(io), t0);
    var req_buf: [320]u8 = undefined;
    const obs_req = try std.fmt.bufPrint(
        &req_buf,
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
            "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Protocol: ra8-rpc, ra8-ticket.{s}\r\n\r\n",
        .{obs_ticket},
    );
    try sock_ready.sendAll(io, obs_client.stream.socket.handle, obs_req, 1000);
    try std.testing.expect(state.pollAllAt(t0));
    try std.testing.expect(state.controllerIndex() == null);

    // Subsequent controller-credentialed peer claims controller cleanly.
    var ctrl_client = try Connection.tcp(io, listener.socket.address);
    defer ctrl_client.close();
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    state.attachStreamAt(try listener.accept(io), t0);
    const ctrl_req =
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Authorization: Bearer ctrl-tok\r\n\r\n";
    try sock_ready.sendAll(io, ctrl_client.stream.socket.handle, ctrl_req, 1000);
    try std.testing.expect(state.pollAllAt(t0));
    try std.testing.expect(state.controllerIndex() != null);
}

fn activePeerCount(state: *const MuxState) usize {
    var count: usize = 0;
    for (&state.peers) |*peer| {
        if (peer.active) count += 1;
    }
    return count;
}

test "mux with --auth-policy rejects missing/bad tokens with 401 and enforces matched Principal caps E2E" {
    const io = std.testing.io;
    const policy_json =
        "{\"tokens\":[{\"id\":\"a1\"," ++
        "\"token_sha256\":\"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824\"," ++
        "\"principal\":\"analyst-1\",\"kind\":\"mcp_analyst\"}]}";
    const pf = try auth_policy_mod.PolicyFile.parseJson(std.testing.allocator, policy_json);

    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const rx_buf = try std.testing.allocator.alloc(u8, served.Server.Env.max_frame);
    defer std.testing.allocator.free(rx_buf);
    var tx_buf: [4096]u8 = undefined;
    var active: served.Context = .{ .scratch = &.{}, .gpa = std.testing.allocator };
    const state = try std.testing.allocator.create(MuxState);
    defer {
        state.closeAll();
        std.testing.allocator.destroy(state);
    }
    state.* = .{
        .allocator = std.testing.allocator,
        .io = io,
        .active = &active,
        .buffers = .{ .rx = rx_buf, .tx = &tx_buf },
        .auth_token = null,
        .auth_policy = &pf,
        .is_unix = false,
    };

    // 1. Missing token -> 401 Unauthorized, peer dropped
    var c_no = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer c_no.close(io);
    const no_auth =
        "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\n\r\n";
    try sock_ready.sendAll(io, c_no.socket.handle, no_auth, 1000);
    try state.acceptAvailable(.{ .tcp = &listener });
    _ = state.pollAll();
    var resp_buf: [512]u8 = undefined;
    try std.testing.expect((try sock_ready.wait(io, c_no.socket.handle, 1000)).any());
    var v1 = [_][]u8{&resp_buf};
    const r1 = try c_no.readWithControl(io, &v1, &.{});
    try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..r1.data_len], "HTTP/1.1 401"));
    try std.testing.expectEqual(@as(usize, 0), activePeerCount(state));

    // 2. Wrong token -> 401 Unauthorized, peer dropped
    var c_bad = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer c_bad.close(io);
    const bad_auth =
        "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\nAuthorization: Bearer nope\r\n\r\n";
    try sock_ready.sendAll(io, c_bad.socket.handle, bad_auth, 1000);
    try state.acceptAvailable(.{ .tcp = &listener });
    _ = state.pollAll();
    try std.testing.expect((try sock_ready.wait(io, c_bad.socket.handle, 1000)).any());
    var v2 = [_][]u8{&resp_buf};
    const r2 = try c_bad.readWithControl(io, &v2, &.{});
    try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..r2.data_len], "HTTP/1.1 401"));
    try std.testing.expectEqual(@as(usize, 0), activePeerCount(state));

    // 3. Valid policy token ("hello") -> 101 + Context.principal populated & enforced by capability_guard
    var c_ok = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer c_ok.close(io);
    const ok_auth =
        "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 13\r\nAuthorization: Bearer hello\r\n\r\n";
    try sock_ready.sendAll(io, c_ok.socket.handle, ok_auth, 1000);
    try state.acceptAvailable(.{ .tcp = &listener });
    _ = state.pollAll();
    try std.testing.expect((try sock_ready.wait(io, c_ok.socket.handle, 1000)).any());
    var v3 = [_][]u8{&resp_buf};
    const r3 = try c_ok.readWithControl(io, &v3, &.{});
    try std.testing.expect(std.mem.startsWith(u8, resp_buf[0..r3.data_len], "HTTP/1.1 101"));
    try std.testing.expectEqualStrings("analyst-1", active.principal.id);

    // capability_guard denies write_register & shell.open for mcp_analyst, allows read_register through guard
    inline for (served.routes) |entry| {
        if (entry[0] == @backingInt(proto.Method.write_register)) {
            const out = entry[1](&active, .{ .core = .cpu0, .register = .r0, .value = 1 });
            try std.testing.expectEqual(proto.app_codes.err_forbidden, @backingInt(out.err));
        } else if (entry[0] == 0x01b0) {
            const out = entry[1](&active, .{ .cwd = "", .cols = 80, .rows = 24 });
            try std.testing.expectEqual(proto.app_codes.err_forbidden, @backingInt(out.err));
        } else if (entry[0] == @backingInt(proto.Method.read_register)) {
            const out = entry[1](&active, .{ .core = .cpu0, .register = .r0 });
            try std.testing.expect(@backingInt(out.err) != proto.app_codes.err_forbidden);
        }
    }
}

test "RA8EMU-1632: stalled handshakes trigger IP ban, per-IP cap, and saturation eviction" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const rx_buf = try std.testing.allocator.alloc(u8, served.Server.Env.max_frame);
    defer std.testing.allocator.free(rx_buf);
    var tx_buf: [4096]u8 = undefined;
    var active: served.Context = .{ .scratch = &.{}, .gpa = std.testing.allocator };
    const state = try std.testing.allocator.create(MuxState);
    defer {
        state.closeAll();
        std.testing.allocator.destroy(state);
    }
    state.* = .{
        .allocator = std.testing.allocator,
        .io = io,
        .active = &active,
        .buffers = .{ .rx = rx_buf, .tx = &tx_buf },
        .auth_token = "human-secret",
        .is_unix = false,
    };

    const t0: i96 = 30_000_000_000;
    // Per-IP handshake cap limits a single IP to default_max_handshakes_per_ip (4) concurrent handshakes.
    var socks: [6]Connection = undefined;
    var opened: usize = 0;
    defer for (0..opened) |i| {
        socks[i].close();
    };
    for (0..6) |i| {
        socks[i] = try Connection.tcp(io, listener.socket.address);
        opened += 1;
        try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
        state.attachStreamAt(try listener.accept(io), t0 + @as(i96, @intCast(i)));
    }
    try std.testing.expectEqual(default_max_handshakes_per_ip, activePeerCount(state));

    // Expire stalled handshakes across 3 batches (12 timeouts >= 10) -> IP banned with 429.
    _ = state.pollAllAt(t0 + default_handshake_deadline_ns + 10);
    for (0..2) |batch| {
        const base = t0 + @as(i96, @intCast((batch + 2))) * default_handshake_deadline_ns;
        var b: [4]Connection = undefined;
        var b_open: usize = 0;
        defer for (0..b_open) |j| {
            b[j].close();
        };
        for (0..4) |j| {
            b[j] = try Connection.tcp(io, listener.socket.address);
            b_open += 1;
            try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
            state.attachStreamAt(try listener.accept(io), base + @as(i96, @intCast(j)));
        }
        _ = state.pollAllAt(base + default_handshake_deadline_ns + 10);
    }
    var banned = try Connection.tcp(io, listener.socket.address);
    defer banned.close();
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    state.attachStreamAt(try listener.accept(io), t0 + 5 * default_handshake_deadline_ns);
    try std.testing.expect((try sock_ready.wait(io, banned.stream.socket.handle, 1000)).any());
    var reply: [128]u8 = undefined;
    var vec = [_][]u8{&reply};
    const got = try banned.stream.readWithControl(io, &vec, &.{});
    try std.testing.expect(std.mem.startsWith(u8, reply[0..got.data_len], "HTTP/1.1 429 Too Many Requests\r\n"));
}
