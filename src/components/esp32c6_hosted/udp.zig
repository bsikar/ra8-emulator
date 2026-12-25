//! Bounded host UDP flows for the ESP32-C6 station bridge.
const std = @import("std");

const dhcp = @import("dhcp.zig");
const eth = @import("eth.zig");
const frame = @import("frame.zig");
const host_net = @import("host_net.zig");
const Queue = @import("queue.zig").Queue;
const Sock = @import("sock.zig").Sock;
const tape = @import("tape/tape.zig");

pub const capacity: usize = 8;

const Key = struct {
    src_ip: [4]u8,
    dst_ip: [4]u8,
    src_port: u16,
    dst_port: u16,

    fn eql(a: Key, b: Key) bool {
        return a.src_port == b.src_port and a.dst_port == b.dst_port and
            std.mem.eql(u8, &a.src_ip, &b.src_ip) and std.mem.eql(u8, &a.dst_ip, &b.dst_ip);
    }
};

const Flow = struct {
    used: bool = false,
    sock: Sock = .{},
    key: Key = undefined,
    route: eth.Route = undefined,
    generation: u64 = 0,
    pending: [eth.udp_payload_max]u8 = undefined,
    pending_len: usize = 0,

    fn close(self: *Flow) void {
        self.sock.close();
        self.* = .{};
    }
};

pub const Bridge = struct {
    flows: [capacity]Flow = @splat(.{}),
    generation: u64 = 0,
    cursor: usize = 0,

    pub fn deinit(self: *Bridge) void {
        for (&self.flows) |*flow| {
            flow.close();
        }
        self.generation = 0;
        self.cursor = 0;
    }
    pub fn active(self: *const Bridge) bool {
        for (self.flows) |flow| if (flow.used) return true;
        return false;
    }

    pub fn forward(self: *Bridge, run: *tape.Tape, net: ?host_net.Net, ip: eth.Ipv4, datagram: eth.Udp) void {
        const key = makeKey(ip, datagram.src_port, datagram.dst_port);
        const index = self.find(key) orelse self.allocate(
            run,
            net,
            key,
            replyRoute(ip, datagram.src_port, datagram.dst_port),
        ) orelse return;
        const flow = &self.flows[index];
        if (flow.pending_len != 0 or datagram.data.len > flow.pending.len) return;
        const sent = flow.sock.send(datagram.data) catch |err| switch (err) {
            error.WouldBlock => {
                @memcpy(flow.pending[0..datagram.data.len], datagram.data);
                flow.pending_len = datagram.data.len;
                return;
            },
            else => {
                if (err == error.ReplayDiverged) run.miss("guest sent a datagram the recording does not have", .{});
                flow.close();
                return;
            },
        };
        if (sent == datagram.data.len) self.touch(flow) else flow.close();
    }

    pub fn poll(self: *Bridge, run: *tape.Tape, queue: *Queue) void {
        for (0..capacity) |step| {
            self.pollOne(run, queue, (self.cursor + step) % capacity);
        }
        self.cursor = (self.cursor + 1) % capacity;
    }

    fn pollOne(self: *Bridge, run: *tape.Tape, queue: *Queue, index: usize) void {
        const flow = &self.flows[index];
        if (!flow.used) return;
        if (flow.pending_len != 0) return self.flushPending(run, flow);
        if (queue.len >= 2) return;
        self.pollRecv(queue, flow);
    }

    fn flushPending(self: *Bridge, run: *tape.Tape, flow: *Flow) void {
        const sent = flow.sock.send(flow.pending[0..flow.pending_len]) catch |err| {
            if (err == error.WouldBlock) return;
            if (err == error.ReplayDiverged) run.miss("guest sent a datagram the recording does not have", .{});
            flow.close();
            return;
        };
        if (sent != flow.pending_len) return flow.close();
        flow.pending_len = 0;
        self.touch(flow);
    }

    fn pollRecv(self: *Bridge, queue: *Queue, flow: *Flow) void {
        var payload: [eth.udp_payload_max + 1]u8 = undefined;
        const got = flow.sock.recv(&payload, .whole_datagram) catch |err| {
            if (err != error.WouldBlock) flow.close();
            return;
        };
        if (got > eth.udp_payload_max) return;
        var ethernet: [frame.max_payload]u8 = undefined;
        const len = eth.udpFrame(&ethernet, flow.route, payload[0..got]) orelse return;
        if (queueEthernet(queue, ethernet[0..len])) self.touch(flow);
    }

    fn allocate(self: *Bridge, run: *tape.Tape, net: ?host_net.Net, key: Key, route: eth.Route) ?usize {
        var sock: Sock = .{};
        const host = tape.Key{ .proto = .udp, .ip = key.dst_ip, .port = key.dst_port };
        _ = sock.connect(run, net, host, hostAddress(key.dst_ip, key.dst_port)) catch return null;
        var index: usize = 0;
        var oldest: ?u64 = null;
        for (&self.flows, 0..) |*flow, i| {
            if (!flow.used) {
                index = i;
                break;
            }
            if (oldest == null or flow.generation < oldest.?) {
                oldest = flow.generation;
                index = i;
            }
        }
        const flow = &self.flows[index];
        if (flow.used) flow.close();
        flow.* = .{ .used = true, .sock = sock, .key = key, .route = route };
        self.touch(flow);
        return index;
    }

    fn touch(self: *Bridge, flow: *Flow) void {
        self.generation +%= 1;
        flow.generation = self.generation;
    }

    fn find(self: *Bridge, key: Key) ?usize {
        for (&self.flows, 0..) |*flow, index| if (flow.used and flow.key.eql(key)) return index;
        return null;
    }
};

fn hostAddress(destination: [4]u8, port: u16) std.Io.net.Ip4Address {
    const host = if (std.mem.eql(u8, &destination, &dhcp.server_ip)) [4]u8{ 127, 0, 0, 1 } else destination;
    return .{ .bytes = host, .port = port };
}

fn makeKey(ip: eth.Ipv4, src_port: u16, dst_port: u16) Key {
    return .{ .src_ip = ip.src_ip, .dst_ip = ip.dst_ip, .src_port = src_port, .dst_port = dst_port };
}

fn replyRoute(ip: eth.Ipv4, src_port: u16, dst_port: u16) eth.Route {
    return .{
        .src_mac = ip.dst_mac,
        .dst_mac = ip.src_mac,
        .src_ip = ip.dst_ip,
        .dst_ip = ip.src_ip,
        .src_port = dst_port,
        .dst_port = src_port,
    };
}

fn queueEthernet(queue: *Queue, ethernet: []const u8) bool {
    var hosted: [frame.frame_size]u8 = undefined;
    frame.build(&hosted, .{ .interface = .sta, .if_num = 0 }, ethernet) catch return false;
    return queue.push(&hosted);
}

const FakeNet = struct {
    var next_fd: usize = 1;
    var open_count: usize = 0;
    var close_count: usize = 0;
    var fail_connect: bool = false;
    var block_send: bool = false;
    var short_send: bool = false;
    var fail_send: bool = false;
    var last_addr: host_net.Address = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 };
    var last_sent: [64]u8 = @splat(0);
    var last_sent_len: usize = 0;
    var recv_buf: [eth.udp_payload_max + 1]u8 = @splat(0);
    var recv_len: usize = 0;
    var recv_ready: bool = false;

    fn reset() void {
        next_fd = 1;
        open_count = 0;
        close_count = 0;
        fail_connect = false;
        block_send = false;
        short_send = false;
        fail_send = false;
        last_addr = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 };
        last_sent_len = 0;
        recv_len = 0;
        recv_ready = false;
    }

    fn net() host_net.Net {
        return .{
            .open = open,
            .connect = connect,
            .writable = writable,
            .finished = finished,
            .send = send,
            .recv = recv,
            .shutdownSend = shutdownSend,
            .close = close,
        };
    }

    fn open(_: host_net.Kind) !host_net.Handle {
        open_count += 1;
        const h: host_net.Handle = @fromBackingInt(next_fd);
        next_fd += 1;
        return h;
    }
    fn connect(_: host_net.Handle, address: host_net.Address) !host_net.Connect {
        last_addr = address;
        if (fail_connect) return error.ConnectionRefused;
        return .done;
    }
    fn writable(_: host_net.Handle) !bool {
        return true;
    }
    fn finished(_: host_net.Handle) !void {}
    fn send(_: host_net.Handle, bytes: []const u8) !usize {
        if (fail_send) return error.BrokenPipe;
        if (block_send) return error.WouldBlock;
        const copy = @min(bytes.len, last_sent.len);
        @memcpy(last_sent[0..copy], bytes[0..copy]);
        last_sent_len = copy;
        return if (short_send and bytes.len > 1) bytes.len - 1 else bytes.len;
    }
    fn recv(_: host_net.Handle, out: []u8, _: host_net.Receive) !usize {
        if (!recv_ready) return error.WouldBlock;
        recv_ready = false;
        const copy = @min(recv_len, out.len);
        @memcpy(out[0..copy], recv_buf[0..copy]);
        return recv_len;
    }
    fn shutdownSend(_: host_net.Handle) !void {}
    fn close(_: host_net.Handle) void {
        close_count += 1;
    }
};

fn testIp(dst: [4]u8) eth.Ipv4 {
    return .{
        .src_mac = .{ 0x02, 0, 0, 0, 0, 1 },
        .dst_mac = .{ 0x02, 0, 0, 0, 0, 2 },
        .src_ip = .{ 198, 51, 100, 9 },
        .dst_ip = dst,
        .protocol = 17,
        .transport = &.{},
    };
}

test "udp bridge queues blocked sends, flushes on poll, and delivers host replies" {
    FakeNet.reset();
    var bridge: Bridge = .{};
    defer bridge.deinit();
    var run: tape.Tape = .{};
    var queue: Queue = .{};

    FakeNet.block_send = true;
    bridge.forward(&run, FakeNet.net(), testIp(dhcp.server_ip), .{ .src_port = 4000, .dst_port = 5000, .data = "ping" });
    try std.testing.expect(bridge.active());
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &FakeNet.last_addr.bytes);
    try std.testing.expectEqual(@as(usize, 0), FakeNet.last_sent_len);

    FakeNet.block_send = false;
    bridge.poll(&run, &queue);
    try std.testing.expectEqualStrings("ping", FakeNet.last_sent[0..FakeNet.last_sent_len]);

    @memcpy(FakeNet.recv_buf[0..4], "pong");
    FakeNet.recv_len = 4;
    FakeNet.recv_ready = true;
    bridge.poll(&run, &queue);
    try std.testing.expectEqual(@as(usize, 1), queue.len);
}

test "udp bridge preserves active flows when connect fails and evicts LRU on success" {
    FakeNet.reset();
    var bridge: Bridge = .{};
    defer bridge.deinit();
    var run: tape.Tape = .{};
    const ip = testIp(.{ 203, 0, 113, 1 });

    for (0..capacity) |i| {
        bridge.forward(&run, FakeNet.net(), ip, .{ .src_port = @intCast(1000 + i), .dst_port = 9000, .data = "a" });
    }
    try std.testing.expectEqual(capacity, FakeNet.open_count);
    try std.testing.expectEqual(@as(usize, 0), FakeNet.close_count);

    // Failed 9th connect must not evict any existing active flow.
    FakeNet.fail_connect = true;
    bridge.forward(&run, FakeNet.net(), ip, .{ .src_port = 2000, .dst_port = 9000, .data = "b" });
    try std.testing.expectEqual(@as(usize, 1), FakeNet.close_count);
    try std.testing.expect(bridge.find(makeKey(ip, 1000, 9000)) != null);

    // Touch slot 0 so slot 1 becomes LRU, then verify slot 1 is evicted on 9th connect.
    FakeNet.fail_connect = false;
    bridge.forward(&run, FakeNet.net(), ip, .{ .src_port = 1000, .dst_port = 9000, .data = "c" });
    bridge.forward(&run, FakeNet.net(), ip, .{ .src_port = 2001, .dst_port = 9000, .data = "d" });
    try std.testing.expect(bridge.find(makeKey(ip, 1000, 9000)) != null);
    try std.testing.expect(bridge.find(makeKey(ip, 1001, 9000)) == null);
    try std.testing.expect(bridge.find(makeKey(ip, 2001, 9000)) != null);
}

test "udp bridge handles oversize payloads, short sends, and hard send failures" {
    FakeNet.reset();
    var bridge: Bridge = .{};
    defer bridge.deinit();
    var run: tape.Tape = .{};
    var queue: Queue = .{};
    const ip = testIp(.{ 203, 0, 113, 2 });

    var big: [eth.udp_payload_max + 1]u8 = @splat(0x55);
    bridge.forward(&run, FakeNet.net(), ip, .{ .src_port = 3000, .dst_port = 9000, .data = &big });
    try std.testing.expectEqual(@as(usize, 0), FakeNet.last_sent_len);

    // Oversize host datagram is dropped without closing the flow.
    FakeNet.recv_len = eth.udp_payload_max + 1;
    FakeNet.recv_ready = true;
    bridge.poll(&run, &queue);
    try std.testing.expect(bridge.active());
    try std.testing.expectEqual(@as(usize, 0), queue.len);

    // Short send closes the flow cleanly.
    FakeNet.short_send = true;
    bridge.forward(&run, FakeNet.net(), ip, .{ .src_port = 3000, .dst_port = 9000, .data = "xy" });
    try std.testing.expect(!bridge.active());

    // Hard send error closes the flow cleanly.
    FakeNet.short_send = false;
    FakeNet.fail_send = true;
    bridge.forward(&run, FakeNet.net(), ip, .{ .src_port = 3001, .dst_port = 9000, .data = "z" });
    try std.testing.expect(!bridge.active());
}
