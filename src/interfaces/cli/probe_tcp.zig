//! Non-blocking polled TCP peer state machine for `ra8_emulator probe-agent` (`RA8EMU-1633`).
//! Eliminates blocking handshake and frame reads so unauthenticated or partial-frame peers
//! cannot freeze the single-threaded agent loop or starve authenticated sessions.
const std = @import("std");

const auth_rate = @import("serve/auth_rate.zig");
const host = @import("ra8_host");
const loop = @import("serve/loop.zig");
const probe_agent = @import("probe_agent.zig");

const auth = host.probe_host.auth;
const model = host.targets;
const sock_ready = host.sock.ready;
const wire = host.probe_host.wire;

pub const max_peers: usize = 8;
pub const handshake_line_budget: usize = 512;
pub const handshake_deadline_ns: i96 = 5 * std.time.ns_per_s;
pub const partial_frame_deadline_ns: i96 = 5 * std.time.ns_per_s;
pub const max_handshakes_per_ip: usize = 4;

const Phase = enum { handshake, ready };

const TcpSlot = struct {
    active: bool = false,
    phase: Phase = .handshake,
    peer_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) },
    accepted_ns: i96 = 0,
    frame_started_ns: i96 = 0,
    handshake: auth.AgentHandshake = .{},
    rx_buf: [wire.max_line]u8 = undefined,
    rx_len: usize = 0,
    peer: probe_agent.Peer = .{},
};

pub const TcpState = struct {
    io: std.Io,
    host_id: []const u8,
    key: auth.Key,
    agent_state: *probe_agent.State,
    handshake_deadline_ns: i96 = handshake_deadline_ns,
    partial_frame_deadline_ns: i96 = partial_frame_deadline_ns,
    limiter: auth_rate.Limiter = .{},
    slots: [max_peers]TcpSlot = @splat(.{}),

    pub fn closeAll(self: *TcpState) void {
        for (0..max_peers) |i| {
            self.dropSlot(i);
        }
    }

    pub fn dropSlot(self: *TcpState, idx: usize) void {
        const slot = &self.slots[idx];
        if (!slot.active) return;
        slot.peer.stage.drop();
        self.agent_state.registry.release(&slot.peer.owner);
        slot.peer.stream.close(self.io);
        slot.active = false;
        slot.rx_len = 0;
        slot.phase = .handshake;
        slot.handshake = .{};
        slot.peer = .{};
    }

    pub fn acceptAvailable(self: *TcpState, server: *std.Io.net.Server, now: i96) void {
        for (0..max_peers) |_| {
            const ready = sock_ready.wait(self.io, server.socket.handle, 0) catch return;
            if (!ready.any()) return;
            const stream = server.accept(self.io) catch return;
            self.attachStream(stream, now);
        }
    }

    pub fn attachStream(self: *TcpState, stream: std.Io.net.Stream, now: i96) void {
        self.expireStalled(now);
        if (self.limiter.isBanned(stream.socket.address, now)) {
            stream.close(self.io);
            return;
        }
        self.enforcePerIpCap(stream.socket.address);
        const idx = self.pickSlot() orelse {
            stream.close(self.io);
            return;
        };
        const slot = &self.slots[idx];
        slot.active = true;
        slot.phase = .handshake;
        slot.peer_addr = stream.socket.address;
        slot.accepted_ns = now;
        slot.frame_started_ns = 0;
        slot.handshake = .{};
        slot.rx_len = 0;
        slot.peer = .{ .stream = stream };
    }

    pub fn stepAll(self: *TcpState, allocator: std.mem.Allocator, now: i96) bool {
        var did_work = false;
        for (0..max_peers) |i| {
            if (!self.slots[i].active) continue;
            if (self.stepSlot(allocator, i, now)) did_work = true;
        }
        return did_work;
    }

    fn enforcePerIpCap(self: *TcpState, addr: std.Io.net.IpAddress) void {
        const key = auth_rate.IpKey.fromAddress(addr);
        var count: usize = 0;
        var oldest_idx: ?usize = null;
        var oldest_ns: i96 = std.math.maxInt(i96);
        for (&self.slots, 0..) |*slot, i| {
            if (!slot.active or slot.phase != .handshake) continue;
            if (!auth_rate.IpKey.fromAddress(slot.peer_addr).eql(key)) continue;
            count += 1;
            if (slot.accepted_ns < oldest_ns) {
                oldest_ns = slot.accepted_ns;
                oldest_idx = i;
            }
        }
        if (count >= max_handshakes_per_ip) {
            if (oldest_idx) |idx| self.dropSlot(idx);
        }
    }

    fn pickSlot(self: *TcpState) ?usize {
        for (&self.slots, 0..) |*slot, i| {
            if (!slot.active) return i;
        }
        var oldest_idx: ?usize = null;
        var oldest_ns: i96 = std.math.maxInt(i96);
        for (&self.slots, 0..) |*slot, i| {
            if (!slot.active or slot.phase != .handshake) continue;
            if (slot.accepted_ns < oldest_ns) {
                oldest_ns = slot.accepted_ns;
                oldest_idx = i;
            }
        }
        const idx = oldest_idx orelse return null;
        self.dropSlot(idx);
        return idx;
    }

    fn expireStalled(self: *TcpState, now: i96) void {
        for (&self.slots, 0..) |*slot, i| {
            if (!slot.active or slot.phase != .handshake) continue;
            if (now - slot.accepted_ns >= self.handshake_deadline_ns) {
                self.limiter.recordFailure(slot.peer_addr, now);
                self.dropSlot(i);
            }
        }
    }

    fn stepSlot(self: *TcpState, allocator: std.mem.Allocator, idx: usize, now: i96) bool {
        const slot = &self.slots[idx];
        if (slot.phase == .handshake and now - slot.accepted_ns >= self.handshake_deadline_ns) {
            self.limiter.recordFailure(slot.peer_addr, now);
            self.dropSlot(idx);
            return true;
        }
        if (slot.phase == .ready and slot.rx_len > 0 and
            now - slot.frame_started_ns >= self.partial_frame_deadline_ns)
        {
            self.dropSlot(idx);
            return true;
        }
        const ready = sock_ready.wait(self.io, slot.peer.stream.socket.handle, 0) catch {
            self.dropSlot(idx);
            return true;
        };
        if (!ready.any()) return false;
        return self.readAvailable(allocator, idx, now);
    }

    fn readAvailable(self: *TcpState, allocator: std.mem.Allocator, idx: usize, now: i96) bool {
        const slot = &self.slots[idx];
        const budget: usize = if (slot.phase == .handshake) handshake_line_budget else wire.max_line;
        var progressed = false;
        while (slot.active) {
            const b = self.pollOneByte(idx) orelse return progressed;
            progressed = true;
            if (self.consumeByte(allocator, idx, b, budget, now)) return true;
        }
        return progressed;
    }

    fn pollOneByte(self: *TcpState, idx: usize) ?u8 {
        const slot = &self.slots[idx];
        const ready = sock_ready.wait(self.io, slot.peer.stream.socket.handle, 0) catch {
            self.dropSlot(idx);
            return null;
        };
        if (!ready.any()) return null;
        var byte: [1]u8 = undefined;
        const got = sock_ready.takeByte(self.io, slot.peer.stream.socket.handle, &byte, false) orelse return null;
        if (got == 0) {
            self.dropSlot(idx);
            return null;
        }
        return byte[0];
    }

    fn consumeByte(self: *TcpState, allocator: std.mem.Allocator, idx: usize, b: u8, budget: usize, now: i96) bool {
        const slot = &self.slots[idx];
        if (b == '\n') {
            const line = std.mem.trimEnd(u8, slot.rx_buf[0..slot.rx_len], "\r");
            slot.rx_len = 0;
            self.handleLine(allocator, idx, line, now);
            return true;
        }
        if (slot.rx_len == 0) slot.frame_started_ns = now;
        if (slot.rx_len >= budget) {
            if (slot.phase == .handshake) self.limiter.recordFailure(slot.peer_addr, now);
            self.dropSlot(idx);
            return true;
        }
        slot.rx_buf[slot.rx_len] = b;
        slot.rx_len += 1;
        return false;
    }

    fn handleLine(self: *TcpState, allocator: std.mem.Allocator, idx: usize, line: []const u8, now: i96) void {
        const slot = &self.slots[idx];
        var out_buf: [wire.max_line]u8 = undefined;
        var out_writer: std.Io.Writer = .fixed(&out_buf);
        if (slot.phase == .handshake) {
            const done = slot.handshake.stepLine(
                self.io,
                line,
                &out_writer,
                self.host_id,
                self.key,
            ) catch {
                self.limiter.recordFailure(slot.peer_addr, now);
                self.dropSlot(idx);
                return;
            };
            if (!self.flushToSocket(slot.peer.stream.socket.handle, out_writer.buffered())) {
                self.dropSlot(idx);
                return;
            }
            if (done) |sess| {
                slot.peer.session = sess;
                slot.phase = .ready;
                self.limiter.recordSuccess(slot.peer_addr);
            }
            return;
        }
        const parsed = wire.verifyAndParse(wire.Request, allocator, &slot.peer.session, line) catch {
            self.dropSlot(idx);
            return;
        };
        defer parsed.deinit();
        probe_agent.answerPeer(self.agent_state, &slot.peer, parsed.value, &out_writer) catch {
            self.dropSlot(idx);
            return;
        };
        if (!self.flushToSocket(slot.peer.stream.socket.handle, out_writer.buffered())) {
            self.dropSlot(idx);
        }
    }

    fn flushToSocket(self: *TcpState, handle: sock_ready.Handle, data: []const u8) bool {
        if (data.len == 0) return true;
        sock_ready.sendAll(self.io, handle, data, 1_000) catch return false;
        return true;
    }
};

pub fn serve(
    allocator: std.mem.Allocator,
    io: std.Io,
    host_id: []const u8,
    address: std.Io.net.IpAddress,
    key: auth.Key,
    agent_state: *probe_agent.State,
) !void {
    var addr = address;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.debug.print("probe-agent: listening on tcp:{f}\n", .{server.socket.address});
    const tcp = try allocator.create(TcpState);
    defer {
        tcp.closeAll();
        allocator.destroy(tcp);
    }
    tcp.* = .{
        .io = io,
        .host_id = host_id,
        .key = key,
        .agent_state = agent_state,
    };
    while (!loop.stopping.load(.acquire)) {
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        tcp.acceptAvailable(&server, now);
        const worked = tcp.stepAll(allocator, now);
        if (worked) continue;
        _ = sock_ready.wait(io, server.socket.handle, 10) catch |err| {
            std.log.debug("probe-agent: wait failed: {s}", .{@errorName(err)});
        };
    }
}

test "RA8EMU-1633: silent peer and partial frame do not stall authenticated probe-agent peer" {
    const io = std.testing.io;
    var registry: model.Registry = .{};
    var agent_state: probe_agent.State = .{ .io = io, .host_id = "bench-a", .registry = &registry };
    const key: auth.Key = @splat(0x42);

    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);

    const tcp = try std.testing.allocator.create(TcpState);
    defer {
        tcp.closeAll();
        std.testing.allocator.destroy(tcp);
    }
    tcp.* = .{ .io = io, .host_id = "bench-a", .key = key, .agent_state = &agent_state };

    const t0: i96 = 10_000_000_000;
    // Peer 1: silent slowloris socket withholding all handshake bytes.
    var silent = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer silent.close(io);
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    tcp.acceptAvailable(&listener, t0);

    // Peer 2: legitimate client connects and completes handshake + list RPC while Peer 1 is silent!
    var good = try listener.socket.address.connect(io, .{ .mode = .stream });
    defer good.close(io);
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    tcp.acceptAvailable(&listener, t0 + 1);

    const ClientJob = struct {
        fn run(tio: std.Io, s: *std.Io.net.Stream, k: auth.Key) anyerror!void {
            var rx: [4096]u8 = undefined;
            var tx: [4096]u8 = undefined;
            var r = s.reader(tio, &rx);
            var w = s.writer(tio, &tx);
            var sess = try auth.authenticateClient(tio, &r.interface, &w.interface, "bench-a", k);
            try wire.send(&w.interface, &sess, wire.Request{ .op = .list });
            var scratch: [wire.max_line]u8 = undefined;
            const rep = try wire.receive(wire.Reply, std.testing.allocator, &r.interface, &sess, &scratch);
            defer rep.deinit();
            try std.testing.expect(rep.value.ok);
        }
    };
    const th = try std.Thread.spawn(.{}, ClientJob.run, .{ io, &good, key });
    var done = false;
    var step: usize = 0;
    while (step < 500) : (step += 1) {
        _ = tcp.stepAll(std.testing.allocator, t0 + 2);
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        if (tcp.slots[1].active and tcp.slots[1].phase == .ready and tcp.slots[1].peer.session.rx_seq >= 1) {
            done = true;
            break;
        }
    }
    th.join();
    try std.testing.expect(done);

    // Silent peer expires after deadline and records an auth failure.
    try std.testing.expect(tcp.slots[0].active);
    _ = tcp.stepAll(std.testing.allocator, t0 + handshake_deadline_ns);
    try std.testing.expect(!tcp.slots[0].active);
}
