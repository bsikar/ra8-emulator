//! Host TCP/UDP sockets behind the ESP32-C6 station interface.
const route_mod = @import("route.zig");
const std = @import("std");

const dhcp = @import("dhcp.zig");
const dns = @import("dns/dns.zig");
const dns_host = @import("dns/host.zig");
const eth = @import("eth.zig");
const frame = @import("frame.zig");
const host_net = @import("host_net.zig");
const Queue = @import("queue.zig").Queue;
const tape = @import("tape/tape.zig");
const udp_net = @import("udp.zig");
const worker = @import("worker.zig");

pub const tcp_capacity: usize = 8;
const guest_window: u16 = eth.tcp_payload_max;
pub const network_queue_limit: usize = 2;

pub const Result = enum { unhandled, handled };
pub const Hold = @import("hold.zig").Hold;
pub const Landing = @import("hold.zig").Landing;
const landing_mod = @import("landing.zig");

const tcp_flow = @import("tcp_flow.zig");

const Key = tcp_flow.Key;
const TcpFlow = tcp_flow.TcpFlow;

pub const Bridge = struct {
    tcp_flows: [tcp_capacity]TcpFlow = @splat(.{}),
    udp_bridge: udp_net.Bridge = .{},
    resolver: dns.Resolver = .{},
    tcp_cursor: usize = 0,
    dns_bridge: dns_host.Host = .{},
    tape: tape.Tape = .{},
    /// The host network the application handed over; none opens no socket.
    net: ?host_net.Net = null,
    /// The background worker DNS lookups run on; none resolves inline.
    worker: ?worker.Worker = null,
    /// The application's hold on host traffic (hold.zig); none never holds.
    hold: ?Hold = null,
    /// The application's record of host frames (hold.zig); none records nothing.
    landing: ?Landing = null,

    pub fn deinit(self: *Bridge) void {
        self.closeFlows();
        self.tape.deinit();
    }

    /// Host attachments and the tape outlive restored guest connections.
    pub fn closeFlows(self: *Bridge) void {
        for (&self.tcp_flows) |*flow| {
            flow.close();
        }
        self.udp_bridge.deinit();
        self.dns_bridge.deinit();
        self.tcp_cursor = 0;
    }
    pub fn active(self: *const Bridge) bool {
        if (self.dns_bridge.job != null or self.udp_bridge.active()) return true;
        for (self.tcp_flows) |flow| if (flow.state != .empty) return true;
        return false;
    }

    /// Consumes supported station IPv4 traffic. Synthetic DHCP/ARP/ICMP run first.
    pub fn forward(self: *Bridge, queue: *Queue, ethernet: []const u8) Result {
        const ip = eth.ipv4(ethernet) orelse return .unhandled;
        if (landing_mod.enter(self.landing, self.hold, queue, .forward)) return .handled;
        const before = queue.len;
        defer _ = landing_mod.report(self.landing, queue, before, .forward, .bytes);
        if (ip.protocol == eth.proto_udp) {
            const datagram = eth.udp(ethernet) orelse return .handled;
            if (datagram.dst_port == dns.port and std.mem.eql(u8, &ip.dst_ip, &dhcp.server_ip)) {
                self.forwardDns(queue, ip, datagram);
            } else self.udp_bridge.forward(&self.tape, self.net, ip, datagram);
            return .handled;
        }
        if (ip.protocol == eth.proto_tcp) {
            const segment = eth.tcp(ip) orelse return .handled;
            self.forwardTcp(queue, ip, segment);
            return .handled;
        }
        return .unhandled;
    }

    /// Advances every live nonblocking socket without waiting.
    pub fn poll(self: *Bridge, queue: *Queue) void {
        if (landing_mod.enter(self.landing, self.hold, queue, .poll)) return;
        const before = queue.len;
        self.dns_bridge.poll(&self.tape, queue, network_queue_limit);
        const mark = landing_mod.report(self.landing, queue, before, .poll, .answer);
        defer _ = landing_mod.report(self.landing, queue, mark, .poll, .bytes);
        for (0..tcp_capacity) |step| {
            if (queue.len >= network_queue_limit) break;
            const index = (self.tcp_cursor + step) % tcp_capacity;
            self.pollTcp(queue, index);
        }
        self.tcp_cursor = (self.tcp_cursor + 1) % tcp_capacity;
        if (queue.len < network_queue_limit) self.udp_bridge.poll(&self.tape, queue);
    }

    fn forwardDns(self: *Bridge, queue: *Queue, ip: eth.Ipv4, datagram: eth.Udp) void {
        const route = route_mod.replyRoute(ip, datagram.src_port, datagram.dst_port);
        if (self.tape.mode != .replay) return self.dns_bridge.start(datagram.data, route, self.resolver, self.worker);
        var answer: [eth.udp_payload_max]u8 = undefined;
        const recorded = self.tape.loadDns(datagram.data, &answer) orelse return;
        var ethernet: [frame.max_payload]u8 = undefined;
        const len = eth.udpFrame(&ethernet, route, recorded) orelse return;
        _ = queueEthernet(queue, ethernet[0..len]);
    }

    fn forwardTcp(self: *Bridge, queue: *Queue, ip: eth.Ipv4, segment: eth.Tcp) void {
        const key = route_mod.makeKey(ip, segment.src_port, segment.dst_port);
        const found = self.findTcp(key);
        if (segment.flags & eth.TcpFlag.syn != 0) {
            self.acceptSyn(queue, ip, segment, key, found);
            return;
        }
        const index = found orelse return;
        const flow = &self.tcp_flows[index];
        if (segment.flags & eth.TcpFlag.rst != 0) {
            flow.close();
            return;
        }
        if (flow.state != .established) return;
        self.handleEstablished(queue, index, segment);
    }

    fn handleEstablished(self: *Bridge, queue: *Queue, index: usize, segment: eth.Tcp) void {
        const flow = &self.tcp_flows[index];
        if (seqAfter(segment.ack, flow.server_next)) {
            flow.control = .reset;
            self.queueControl(queue, index);
            return;
        }
        updateGuestAck(flow, segment);
        if (segment.seq != flow.guest_next or !stageGuestPayload(flow, segment.data)) {
            flow.control = .ack;
            self.queueControl(queue, index);
            return;
        }
        const has_fin = segment.flags & eth.TcpFlag.fin != 0;
        if (has_fin) {
            flow.guest_next +%= 1;
            flow.guest_fin = true;
            flow.shutdown_pending = true;
        }
        if (segment.data.len != 0 or has_fin) {
            flow.control = .ack;
            self.queueControl(queue, index);
        }
        if (flow.control == .none) self.releaseClosed(index);
    }

    fn updateGuestAck(flow: *TcpFlow, segment: eth.Tcp) void {
        if (!seqAfter(flow.guest_ack, segment.ack) and !seqAfter(segment.ack, flow.server_next)) {
            flow.guest_ack = segment.ack;
            flow.receive_window = segment.window;
        }
        if (flow.host_fin_sent and segment.ack == flow.server_next) flow.host_fin_acked = true;
    }

    fn stageGuestPayload(flow: *TcpFlow, data: []const u8) bool {
        if (data.len == 0) return true;
        if (flow.pending_len != 0 or data.len > flow.pending.len) return false;
        @memcpy(flow.pending[0..data.len], data);
        flow.pending_len = data.len;
        flow.pending_at = 0;
        flow.guest_next +%= @intCast(data.len);
        return true;
    }

    fn acceptSyn(self: *Bridge, queue: *Queue, ip: eth.Ipv4, segment: eth.Tcp, key: Key, found: ?usize) void {
        const reply = route_mod.replyRoute(ip, segment.src_port, segment.dst_port);
        const index = found orelse self.freeTcp() orelse {
            self.queueStatelessReset(queue, reply, segment.seq +% 1);
            return;
        };
        if (found != null) {
            const flow = &self.tcp_flows[index];
            if (flow.opening_syn == segment.seq) {
                if (flow.state == .established) flow.control = .syn_ack;
                self.queueControl(queue, index);
                return;
            }
            flow.close();
        }
        self.openTcp(queue, index, key, reply, segment.seq, segment.window);
    }

    fn openTcp(self: *Bridge, queue: *Queue, index: usize, key: Key, route: eth.Route, syn: u32, window: u16) void {
        const flow = &self.tcp_flows[index];
        flow.* = .{
            .state = .connecting,
            .key = key,
            .route = route,
            .opening_syn = syn,
            .guest_next = syn +% 1,
            .server_next = 0xC6000000 +% @as(u32, @intCast(index)) +% 1,
            .guest_ack = 0xC6000000 +% @as(u32, @intCast(index)) +% 1,
            .receive_window = window,
        };
        const host = tape.Key{ .proto = .tcp, .ip = key.dst_ip, .port = key.dst_port };
        const opened = flow.sock.connect(
            &self.tape,
            self.net,
            host,
            route_mod.hostAddress(
                key.dst_ip,
                key.dst_port,
            ),
        ) catch {
            flow.state = .reset_pending;
            flow.control = .reset;
            self.queueControl(queue, index);
            return;
        };
        if (opened == .pending) return;
        flow.state = .established;
        flow.control = .syn_ack;
        self.queueControl(queue, index);
    }

    fn pollTcp(self: *Bridge, queue: *Queue, index: usize) void {
        const flow = &self.tcp_flows[index];
        if (flow.state == .empty) return;
        if (flow.control != .none) return self.queueControl(queue, index);
        if (flow.state == .connecting) return self.pollTcpConnecting(queue, index);
        if (flow.pending_at < flow.pending_len) return self.pollTcpSend(index);
        if (flow.shutdown_pending) return self.pollTcpShutdown(index);
        if (queue.len >= network_queue_limit or flow.host_fin_sent) return self.releaseClosed(index);
        self.pollTcpRecv(queue, index);
    }

    fn pollTcpConnecting(self: *Bridge, queue: *Queue, index: usize) void {
        const flow = &self.tcp_flows[index];
        const done = flow.sock.ready() catch return self.hardTcpError(index);
        if (!done) return;
        flow.state = .established;
        flow.control = .syn_ack;
        self.queueControl(queue, index);
    }

    fn pollTcpSend(self: *Bridge, index: usize) void {
        const flow = &self.tcp_flows[index];
        const sent = flow.sock.send(flow.pending[flow.pending_at..flow.pending_len]) catch |err| {
            if (err == error.WouldBlock) return;
            if (err == error.ReplayDiverged) self.tape.miss("guest sent bytes the recording does not have", .{});
            self.hardTcpError(index);
            return;
        };
        flow.pending_at += sent;
        if (flow.pending_at == flow.pending_len) {
            flow.pending_len = 0;
            flow.pending_at = 0;
            flow.control = .window_update;
        }
    }

    fn pollTcpShutdown(self: *Bridge, index: usize) void {
        const flow = &self.tcp_flows[index];
        flow.sock.shutdownSend() catch return self.hardTcpError(index);
        flow.shutdown_pending = false;
    }

    fn pollTcpRecv(self: *Bridge, queue: *Queue, index: usize) void {
        const flow = &self.tcp_flows[index];
        const in_flight = flow.server_next -% flow.guest_ack;
        if (in_flight >= flow.receive_window) return;
        const available: usize = @intCast(flow.receive_window - @as(u16, @intCast(in_flight)));
        var payload: [eth.tcp_payload_max]u8 = undefined;
        const got = flow.sock.recv(payload[0..@min(payload.len, available)], .copied) catch |err| {
            if (err != error.WouldBlock) self.hardTcpError(index);
            return;
        };
        if (got == 0) {
            flow.control = .fin;
            self.queueControl(queue, index);
            return;
        }
        if (self.queueTcp(
            queue,
            flow.route,
            flow.server_next,
            flow.guest_next,
            eth.TcpFlag.psh | eth.TcpFlag.ack,
            guest_window,
            payload[0..got],
        )) {
            flow.server_next +%= @intCast(got);
        }
    }

    fn queueControl(self: *Bridge, queue: *Queue, index: usize) void {
        const flow = &self.tcp_flows[index];
        if (flow.control == .none) return;
        var seq = flow.server_next;
        const acknowledgement = flow.guest_next;
        var flags: u8 = eth.TcpFlag.ack;
        var window: u16 = if (flow.pending_len == 0) guest_window else 0;
        switch (flow.control) {
            .none => unreachable,
            .syn_ack => {
                seq = flow.server_next -% 1;
                flags = eth.TcpFlag.syn | eth.TcpFlag.ack;
                window = guest_window;
            },
            .ack => {},
            .window_update => window = guest_window,
            .fin => flags = eth.TcpFlag.fin | eth.TcpFlag.ack,
            .reset => {
                flags = eth.TcpFlag.rst | eth.TcpFlag.ack;
                window = 0;
                if (flow.state == .reset_pending) seq = 0;
            },
        }
        if (!self.queueTcp(queue, flow.route, seq, acknowledgement, flags, window, &.{})) return;
        const sent = flow.control;
        flow.control = .none;
        switch (sent) {
            .fin => {
                flow.server_next +%= 1;
                flow.host_fin_sent = true;
            },
            .reset => flow.close(),
            else => {},
        }
    }

    fn hardTcpError(self: *Bridge, index: usize) void {
        const flow = &self.tcp_flows[index];
        flow.sock.close();
        flow.control = .reset;
        if (flow.state == .connecting) flow.state = .reset_pending;
    }

    fn releaseClosed(self: *Bridge, index: usize) void {
        const flow = &self.tcp_flows[index];
        if (flow.guest_fin and flow.host_fin_sent and flow.host_fin_acked and
            flow.pending_len == 0 and !flow.shutdown_pending and flow.control == .none) flow.close();
    }

    fn queueTcp(
        self: *Bridge,
        queue: *Queue,
        route: eth.Route,
        seq: u32,
        acknowledgement: u32,
        flags: u8,
        window: u16,
        payload: []const u8,
    ) bool {
        _ = self;
        if (queue.len >= network_queue_limit) return false;
        var ethernet: [frame.max_payload]u8 = undefined;
        const len = eth.tcpFrame(&ethernet, route, seq, acknowledgement, flags, window, payload) orelse return false;
        return queueEthernet(queue, ethernet[0..len]);
    }

    fn queueStatelessReset(self: *Bridge, queue: *Queue, route: eth.Route, acknowledgement: u32) void {
        _ = self.queueTcp(queue, route, 0, acknowledgement, eth.TcpFlag.rst | eth.TcpFlag.ack, 0, &.{});
    }

    fn findTcp(self: *Bridge, key: Key) ?usize {
        for (&self.tcp_flows, 0..) |*flow, index| if (flow.state != .empty and flow.key.eql(key)) return index;
        return null;
    }

    fn freeTcp(self: *Bridge) ?usize {
        for (&self.tcp_flows, 0..) |*flow, index| if (flow.state == .empty) return index;
        return null;
    }
};

fn queueEthernet(queue: *Queue, ethernet: []const u8) bool {
    var hosted: [frame.frame_size]u8 = undefined;
    frame.build(&hosted, .{ .interface = .sta, .if_num = 0 }, ethernet) catch return false;
    return queue.push(&hosted);
}

fn seqAfter(a: u32, b: u32) bool {
    return @as(i32, @bitCast(a -% b)) > 0;
}
