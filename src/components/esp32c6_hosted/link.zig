//! The ESP32-C6 side of the esp-hosted SPI link, one frame at a time.
const std = @import("std");

const dhcp = @import("dhcp.zig");
const event = @import("event.zig");
const frame = @import("frame.zig");
const gateway = @import("gateway.zig");
const gpio = @import("ra8_chip").periph.gpio;
const hosted = @import("hosted.zig");
const net = @import("net.zig");
const Queue = @import("queue.zig").Queue;
const rpc = @import("rpc.zig");
const sci = @import("ra8_chip").periph.sci;
const station = @import("station.zig");

/// Octets of the host capabilities announcement kept for inspection.
pub const caps_capacity: usize = 17;

pub const Link = struct {
    rx: [frame.frame_size]u8 = @splat(0),
    tx: [frame.frame_size]u8 = @splat(0),
    offset: u16 = 0,
    caps_seen: bool = false,
    caps: [caps_capacity]u8 = @splat(0),
    caps_len: u8 = 0,
    boot_queued: bool = false,
    boots_sent: u32 = 0,
    queue: Queue = .{},
    replies_sent: u32 = 0,
    tx_seq: u16 = 0,
    station_state: station.State = .{},
    bridge: net.Bridge = .{},

    /// Clocks one byte in from the host and returns the byte clocked out.
    pub fn exchange(self: *Link, byte: u8) u8 {
        if (self.offset == 0) self.load();
        const out = self.tx[self.offset];
        self.rx[self.offset] = byte;
        self.offset += 1;
        if (self.offset == frame.frame_size) {
            self.offset = 0;
            self.receive();
        }
        return out;
    }

    /// Polls live host sockets only after the esp-hosted boot handshake.
    pub fn poll(self: *Link) void {
        if (self.caps_seen) self.bridge.poll(&self.queue);
    }

    pub fn deinit(self: *Link) void {
        self.bridge.deinit();
    }
    pub fn networkActive(self: *const Link) bool {
        return self.bridge.active();
    }

    /// DATA_READY: high while the transmit queue holds a frame.
    pub fn dataReady(self: *const Link) bool {
        return self.boot_queued or !self.queue.isEmpty();
    }

    fn load(self: *Link) void {
        if (self.boot_queued) {
            self.boot_queued = false;
            event.espInitFrame(&self.tx, 0) catch {
                frame.filler(&self.tx);
                return;
            };
            self.tx_seq +%= 1;
            frame.setSeq(&self.tx, self.tx_seq);
            self.boots_sent +|= 1;
            return;
        }
        if (self.queue.pop(&self.tx)) {
            self.replies_sent +|= 1;
            return;
        }
        frame.filler(&self.tx);
    }

    fn receive(self: *Link) void {
        const got = frame.parse(&self.rx) catch return;
        if (got.header.interface == .priv) self.announce(got.payload);
        if (got.header.interface == .serial) self.serve(got.payload);
        if (got.header.interface == .sta) self.forward(got.payload);
    }

    fn announce(self: *Link, payload: []const u8) void {
        self.caps_seen = true;
        const take = @min(payload.len, caps_capacity);
        @memcpy(self.caps[0..take], payload[0..take]);
        self.caps_len = @intCast(take);
        self.boot_queued = true;
    }

    fn pushSerial(self: *Link, out: *[frame.frame_size]u8) void {
        if (self.queue.len >= self.queue.slots.len) return;
        self.tx_seq +%= 1;
        frame.setSeq(out, self.tx_seq);
        _ = self.queue.push(out);
    }

    /// Answers a known RPC request; none before the host has announced itself.
    fn serve(self: *Link, payload: []const u8) void {
        if (!self.caps_seen) return;
        const proto = rpc.tlvData(payload) orelse return;
        const req = rpc.request(proto) catch return;
        self.applyStationRequest(req);
        var out: [frame.frame_size]u8 = undefined;
        if (!(rpc.answerFrameWithState(&out, req, &self.station_state) catch false)) return;
        self.pushSerial(&out);
        const follow = station.followUpFor(req.id) orelse return;
        station.eventFrameWithState(&out, follow, &self.station_state) catch return;
        self.pushSerial(&out);
    }

    fn applyStationRequest(self: *Link, req: rpc.Request) void {
        switch (req.id) {
            station.Id.req_set_config => if (station.parseSetConfigSsid(req.payload)) |next| {
                self.station_state.setSsid(next);
            },
            station.Id.req_start => self.station_state.started = true,
            station.Id.req_stop => {
                self.station_state.started = false;
                self.station_state.connected = false;
            },
            station.Id.req_connect => self.station_state.connected = true,
            station.Id.req_disconnect => self.station_state.connected = false,
            else => {},
        }
    }

    /// Answers synthetic link services first, then passes IP traffic to host sockets.
    fn forward(self: *Link, payload: []const u8) void {
        if (!self.caps_seen) return;
        var out: [frame.frame_size]u8 = undefined;
        if (dhcp.answerFrame(&out, payload) or gateway.answerFrame(&out, payload)) {
            _ = self.queue.push(&out);
            return;
        }
        _ = self.bridge.forward(&self.queue, payload);
    }
};

/// The host capabilities announcement the firmware sends first.
const caps = [_]u8{ 0x22, 15, 0x44, 1, 0, 0x45, 1, 0x0D, 0x46, 1, 0, 0x47, 1, 80, 0x48, 1, 60 };

fn clock(link: *Link, sent: *const [frame.frame_size]u8, got: *[frame.frame_size]u8) void {
    for (sent, got) |byte, *out| {
        out.* = link.exchange(byte);
    }
}

fn hostFrame(out: *[frame.frame_size]u8, interface: frame.Interface, payload: []const u8) !void {
    try frame.build(out, .{ .interface = interface }, payload);
}

test "an idle link answers with filler and keeps DATA_READY low" {
    var link: Link = .{};
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    frame.filler(&sent);
    clock(&link, &sent, &got);
    try std.testing.expect((try frame.parse(&got)).header.isFiller());
    try std.testing.expect(!link.dataReady());
    try std.testing.expect(!link.caps_seen);
}

test "the caps announcement queues the boot event" {
    var link: Link = .{};
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    try hostFrame(&sent, .priv, &caps);
    clock(&link, &sent, &got);
    try std.testing.expect(link.caps_seen);
    try std.testing.expectEqualSlices(u8, &caps, link.caps[0..link.caps_len]);
    try std.testing.expect(link.dataReady());

    frame.filler(&sent);
    clock(&link, &sent, &got);
    const reply = try frame.parse(&got);
    try std.testing.expectEqual(frame.Interface.serial, reply.header.interface);
    try std.testing.expectEqualSlices(u8, "RPCEvt", reply.payload[3..9]);
    try std.testing.expect(!link.dataReady());
    try std.testing.expectEqual(@as(u32, 1), link.boots_sent);

    clock(&link, &sent, &got);
    try std.testing.expect((try frame.parse(&got)).header.isFiller());
}

test "a frame on another interface leaves the link silent" {
    var link: Link = .{};
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    try hostFrame(&sent, .serial, &.{ 1, 2, 3 });
    clock(&link, &sent, &got);
    try std.testing.expect(!link.caps_seen);
    try std.testing.expect(!link.dataReady());
}

test "a frame with a bad checksum is ignored" {
    var link: Link = .{};
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    try hostFrame(&sent, .priv, &caps);
    sent[6] +%= 1;
    clock(&link, &sent, &got);
    try std.testing.expect(!link.caps_seen);
}

fn spiMode(serial: *sci.Sci) void {
    serial.write(sci.regAddress(hosted.channel, sci.off_ccr3), 4, sci.spi.mod.simple_spi << sci.spi.mod.shift);
    serial.write(sci.regAddress(hosted.channel, sci.off_ccr0), 4, sci.ccr0.te | sci.ccr0.re);
}

fn transfer(serial: *sci.Sci, sent: *const [frame.frame_size]u8, got: *[frame.frame_size]u8) void {
    for (sent, got) |byte, *out| {
        serial.write(sci.regAddress(hosted.channel, sci.off_tdr), 4, byte);
        out.* = @truncate(serial.read(sci.regAddress(hosted.channel, sci.off_rdr), 4));
    }
}

test "caps frame over SCI2 brings back Event_ESPInit with a valid checksum" {
    var serial = sci.Sci.init();
    var pins = gpio.Gpio.init();
    var peer = hosted.C6{};
    peer.init(&serial, &pins);
    spiMode(&serial);

    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    try frame.build(&sent, .{ .interface = .priv }, &caps);
    transfer(&serial, &sent, &got);
    try std.testing.expect((try frame.parse(&got)).header.isFiller());
    try std.testing.expect(pins.pinLevel(hosted.data_ready_port, hosted.data_ready_pin));

    frame.filler(&sent);
    transfer(&serial, &sent, &got);
    const reply = try frame.parse(&got);
    try std.testing.expectEqual(frame.Interface.serial, reply.header.interface);
    try std.testing.expectEqual(frame.checksum(got[0 .. frame.header_size + reply.header.len]), reply.header.checksum);
    try std.testing.expectEqualSlices(u8, "RPCEvt", reply.payload[3..9]);
    try std.testing.expectEqualSlices(u8, &.{ 0x08, 0x03, 0x10, 0x81, 0x06, 0x8A, 0x30, 0x00 }, reply.payload[12..]);
    try std.testing.expect(!pins.pinLevel(hosted.data_ready_port, hosted.data_ready_pin));
}

test "pushSerial does not advance tx_seq when the transmit queue is full" {
    var link: Link = .{};
    var item: [frame.frame_size]u8 = undefined;
    try frame.build(&item, .{ .interface = .serial, .if_num = 0 }, "x");
    var i: usize = 0;
    while (i < link.queue.slots.len) : (i += 1) {
        link.pushSerial(&item);
    }
    const seq_before = link.tx_seq;
    link.pushSerial(&item);
    try std.testing.expectEqual(seq_before, link.tx_seq);
}
