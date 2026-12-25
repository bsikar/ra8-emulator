//! Multiplexed serve loop: 1 Controller + N Read-Only Observers + WS Keepalive.
const builtin = @import("builtin");
const std = @import("std");

const Connection = @import("ra8_rpc").ws_transport.Connection;
const loop = @import("loop.zig");
const rpc = @import("ra8_rpc_wire");
const served = @import("ra8_rpc").session.server;
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;

pub const max_peers: usize = 8;
const obs_rx_bytes: usize = 16 * 1024;
const ping_interval_ns: i96 = 15 * std.time.ns_per_s;
const pong_stale_ns: i96 = 45 * std.time.ns_per_s;
const idle_sleep_ms: u32 = 10;

pub const Options = struct {
    auth_token: ?[]const u8 = null,
};

pub const ServerHandle = union(enum) {
    unix: *sock_unix.Listener,
    tcp: *std.Io.net.Server,

    fn ready(self: ServerHandle, io: std.Io, wait_ms: i32) !bool {
        return switch (self) {
            .unix => |u| (try sock_unix.wait(io, u.handle(), wait_ms)).any(),
            .tcp => |t| (try sock_ready.wait(io, t.socket.handle, wait_ms)).any(),
        };
    }

    fn accept(self: ServerHandle, io: std.Io) !std.Io.net.Stream {
        return switch (self) {
            .unix => |u| u.accept(io),
            .tcp => |t| t.accept(io),
        };
    }
};

const Peer = struct {
    active: bool = false,
    is_controller: bool = false,
    is_unix: bool = false,
    conn: Connection = undefined,
    host: served.Host = undefined,
    ctx: served.Context = undefined,
    obs_rx: [obs_rx_bytes]u8 = undefined,
    fd: std.posix.fd_t = undefined,
    link: loop.Link = .socket,
    last_ping_ns: i96 = 0,
};

const MuxState = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    active: *served.Context,
    buffers: loop.Buffers,
    auth_token: ?[]const u8,
    is_unix: bool,
    peers: [max_peers]Peer = @splat(.{}),

    fn hasController(self: *const MuxState) bool {
        for (self.peers) |peer| {
            if (peer.active and peer.is_controller) return true;
        }
        return false;
    }

    fn controllerIndex(self: *const MuxState) ?usize {
        for (self.peers, 0..) |peer, i| {
            if (peer.active and peer.is_controller) return i;
        }
        return null;
    }

    fn fanoutTransport(self: *MuxState) rpc.Transport {
        return .{ .ctx = self, .vtable = &fanout_vtable };
    }

    fn broadcastEvent(self: *MuxState, bytes: []const u8) void {
        if (bytes.len < 6 or std.mem.readInt(u16, bytes[4..6], .little) != 4) return;
        for (&self.peers, 0..) |*peer, i| {
            if (!peer.active or peer.is_controller or peer.host.server.peer_caps == null) continue;
            peer.conn.transport().send(bytes) catch |err| {
                std.log.debug("serve: dropping stalled observer: {s}", .{@errorName(err)});
                self.dropPeer(i);
            };
        }
    }

    fn dropPeer(self: *MuxState, idx: usize) void {
        const peer = &self.peers[idx];
        if (!peer.active) return;
        const was_ctrl = peer.is_controller;
        if (was_ctrl) {
            self.active.session_change_pending = false;
            if (self.active.custodian) |bridge| bridge.noteControllerDisconnected();
        }
        peer.host.deinit();
        peer.conn.close();
        peer.* = .{};
    }

    fn acceptAvailable(self: *MuxState, server: ServerHandle) !void {
        for (0..max_peers) |_| {
            if (!try server.ready(self.io, 0)) return;
            const stream = server.accept(self.io) catch |err| switch (err) {
                error.WouldBlock => return,
                else => return err,
            };
            self.attachStream(stream);
        }
    }

    fn attachStream(self: *MuxState, stream: std.Io.net.Stream) void {
        if (self.controllerIndex()) |ctrl_idx| {
            const ctrl = &self.peers[ctrl_idx];
            if (loop.closedNow(self.io, ctrl.fd, ctrl.link) catch true) {
                self.dropPeer(ctrl_idx);
            }
        }
        const slot_idx = self.freeSlot() orelse {
            var tmp = if (self.is_unix) Connection.fromUnix(self.io, stream) else Connection.init(self.io, stream);
            tmp.close();
            return;
        };
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        const peer = &self.peers[slot_idx];
        peer.* = .{};
        peer.active = true;
        peer.is_unix = self.is_unix;
        peer.fd = stream.socket.handle;
        peer.link = if (self.is_unix and builtin.os.tag == .windows) .unix_socket else .socket;
        peer.conn = if (self.is_unix) Connection.fromUnix(self.io, stream) else Connection.init(self.io, stream);
        peer.conn.expected_token = self.auth_token;
        peer.last_ping_ns = now;
        if (!self.hasController()) {
            self.initControllerPeer(peer);
        } else {
            self.initObserverPeer(peer);
        }
    }

    fn initControllerPeer(self: *MuxState, peer: *Peer) void {
        peer.is_controller = true;
        self.active.read_only = false;
        peer.host = served.Host.init(self.fanoutTransport(), self.buffers.rx, self.active);
    }

    fn initObserverPeer(self: *MuxState, peer: *Peer) void {
        peer.is_controller = false;
        peer.ctx = cloneObserverCtx(self.active);
        peer.host = served.Host.init(peer.conn.transport(), &peer.obs_rx, &peer.ctx);
    }

    fn syncObserverContexts(self: *MuxState) void {
        for (&self.peers) |*peer| {
            if (!peer.active or peer.is_controller) continue;
            syncObserverCtx(&peer.ctx, self.active);
        }
    }

    fn pollAll(self: *MuxState) bool {
        var did_work = false;
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        for (&self.peers, 0..) |*peer, i| {
            if (!peer.active) continue;
            self.syncObserverContexts();
            const polled = peer.host.poll(self.buffers.tx) catch |err| {
                std.log.debug("serve: peer closed: {s}", .{@errorName(err)});
                self.dropPeer(i);
                continue;
            };
            if (peer.is_controller and peer.conn.wants_observer and peer.host.server.peer_caps == null) {
                self.initObserverPeer(peer);
            }
            if (polled != .idle) {
                did_work = true;
                continue;
            }
            if (loop.closedNow(self.io, peer.fd, peer.link) catch true) {
                self.dropPeer(i);
                continue;
            }
            self.maybePingPeer(peer, i, now);
        }
        self.updateCustodianLiveness(now);
        return did_work;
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

    fn freeSlot(self: *const MuxState) ?usize {
        for (self.peers, 0..) |peer, i| {
            if (!peer.active) return i;
        }
        return null;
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

fn cloneObserverCtx(ctrl: *const served.Context) served.Context {
    var out = ctrl.*;
    out.read_only = true;
    out.pending = null;
    out.session_change_pending = false;
    out.artifact_transfer = .{};
    out.workspace_watches = .{};
    out.chunks = .{};
    out.target_flash = .{};
    out.metrics_state = .{};
    out.topics = .{ 0, 0 };
    out.uart_feed = null;
    out.lcd_feed = null;
    out.lcd_rate = .{ 0, 0 };
    out.lcd_pending = .{ null, null };
    out.lcd_last_ns = .{ 0, 0 };
    out.lcd_holds = 0;
    out.session_feed = null;
    out.trace_feed = null;
    out.advance_ticket = null;
    out.advance_from_ns = 0;
    out.advance_target_ns = 0;
    out.transport_epoch = 0;
    out.transport_last_emit_ns = 0;
    return out;
}

fn syncObserverCtx(obs: *served.Context, ctrl: *const served.Context) void {
    if (obs.session != ctrl.session) {
        obs.topics = .{ 0, 0 };
        obs.pending = null;
        obs.uart_feed = null;
        obs.lcd_feed = null;
        obs.lcd_pending = .{ null, null };
        obs.lcd_holds = 0;
        obs.session_feed = null;
        obs.trace_feed = null;
    }
    inline for (.{
        "session",   "lifecycle",              "targets",             "artifacts",    "project",
        "workspace", "project_base_workspace", "project_base_runner", "build_runner", "workspace_registry",
        "custodian", "shell_manager",          "state",               "listing",      "board_profile",
        "camera",    "mapping",                "peripherals",         "folding",      "profile_toggle",
        "clock",     "modules",                "trace_on",            "thread_names", "host_clock",
        "transport", "wall",                   "worker",              "nav",          "coverage",
        "lab",
    }) |field| {
        @field(obs, field) = @field(ctrl, field);
    }
    obs.read_only = true;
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

test "cloneObserverCtx isolates per-connection owned buffers and syncObserverCtx tracks session replacement" {
    var ctrl: served.Context = .{ .scratch = &.{}, .gpa = std.testing.allocator };
    try ctrl.chunks.begin(std.testing.allocator, 16, 0);
    defer ctrl.chunks.drop();

    var obs = cloneObserverCtx(&ctrl);
    try std.testing.expect(obs.read_only);
    try std.testing.expectEqual(@as(usize, 0), obs.chunks.buffer.len);
    served.forget(&obs);
    try std.testing.expectEqual(@as(usize, 16), ctrl.chunks.buffer.len);

    var dummy_session: @TypeOf(ctrl.session.?.*) = .{ .live = undefined };
    ctrl.session = &dummy_session;
    obs.session = &dummy_session;
    obs.uart_feed = 1;
    obs.lcd_feed = 2;
    ctrl.session = null;
    ctrl.worker = null;
    syncObserverCtx(&obs, &ctrl);
    try std.testing.expect(obs.session == null);
    try std.testing.expect(obs.worker == null);
    try std.testing.expect(obs.uart_feed == null);
    try std.testing.expect(obs.lcd_feed == null);
}
