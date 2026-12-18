//! The access point's DHCP server, as the C6 station sees it.
//!
//! The bench AP leases the board an address once it joins. The model plays
//! that server on the sta interface: a DISCOVER gets an OFFER and a REQUEST
//! gets an ACK, both broadcast from the AP (the station's BSSID) with one
//! fixed lease, so a run needs no host network.
const std = @import("std");

const eth = @import("eth.zig");
const frame = @import("frame.zig");
const Link = @import("link.zig").Link;
const station = @import("station.zig");

const server_port: u16 = 67;
const client_port: u16 = 68;
pub const server_ip = [4]u8{ 192, 168, 4, 1 };
pub const lease_ip = [4]u8{ 192, 168, 4, 2 };
const netmask = [4]u8{ 255, 255, 255, 0 };
const lease_seconds: u32 = 3600;
pub const cookie = [4]u8{ 0x63, 0x82, 0x53, 0x63 };
/// Offset of the options field in a BOOTP message.
const options_at: usize = 240;
/// BOOTP's minimum message size; replies are padded to it.
pub const reply_len: usize = 300;

const MessageType = enum(u8) { discover = 1, offer = 2, request = 3, ack = 5, nak = 6, _ };

/// The DHCP message type (option 53) of `data`, or null when it has none.
fn messageType(data: []const u8) ?MessageType {
    if (data.len < options_at + 3) return null;
    if (!std.mem.eql(u8, data[236..240], &cookie)) return null;
    var i: usize = options_at;
    while (i < data.len) {
        const code = data[i];
        if (code == 255) return null;
        if (code == 0) {
            i += 1;
            continue;
        }
        if (i + 2 >= data.len) return null;
        const len = data[i + 1];
        if (code == 53 and len == 1) return @fromBackingInt(@intCast(data[i + 2]));
        i += 2 + @as(usize, len);
    }
    return null;
}

/// The server's answer to a client message, or null when it gets none.
fn answerTo(kind: MessageType) ?MessageType {
    return switch (kind) {
        .discover => .offer,
        .request => .ack,
        else => null,
    };
}

/// Writes the `kind` reply to client message `request` into out[0..reply_len].
pub fn reply(out: []u8, request: []const u8, kind: MessageType) void {
    @memset(out[0..reply_len], 0);
    out[0] = 2;
    out[1] = 1;
    out[2] = 6;
    @memcpy(out[4..8], request[4..8]);
    @memcpy(out[10..12], request[10..12]);
    @memcpy(out[16..20], &lease_ip);
    @memcpy(out[20..24], &server_ip);
    @memcpy(out[28..44], request[28..44]);
    @memcpy(out[236..240], &cookie);
    var lease: [4]u8 = undefined;
    std.mem.writeInt(u32, &lease, lease_seconds, .big);
    var at = option(out, options_at, 53, &.{@backingInt(kind)});
    at = option(out, at, 54, &server_ip);
    at = option(out, at, 51, &lease);
    at = option(out, at, 1, &netmask);
    at = option(out, at, 3, &server_ip);
    at = option(out, at, 6, &server_ip);
    out[at] = 255;
}

fn option(out: []u8, at: usize, code: u8, value: []const u8) usize {
    out[at] = code;
    out[at + 1] = @intCast(value.len);
    @memcpy(out[at + 2 ..][0..value.len], value);
    return at + 2 + value.len;
}

/// Builds the sta frame answering the DHCP client message in Ethernet frame
/// `ethernet`; false when it is not one the server answers.
pub fn answerFrame(out: *[frame.frame_size]u8, ethernet: []const u8) bool {
    const dgram = eth.udp(ethernet) orelse return false;
    if (dgram.dst_port != server_port or dgram.data.len < options_at) return false;
    if (dgram.data[0] != 1) return false;
    const kind = answerTo(messageType(dgram.data) orelse return false) orelse return false;
    var buf: [eth.headers + reply_len]u8 = undefined;
    reply(buf[eth.headers..], dgram.data, kind);
    const len = eth.wrap(&buf, .{
        .src_mac = station.bssid,
        .dst_mac = @splat(0xFF),
        .src_ip = server_ip,
        .dst_ip = @splat(0xFF),
        .src_port = server_port,
        .dst_port = client_port,
    }, reply_len);
    frame.build(out, .{ .interface = .sta, .if_num = 0 }, buf[0..len]) catch return false;
    return true;
}

const client_mac = [6]u8{ 9, 8, 7, 6, 5, 4 };

/// A client BOOTP message of `kind` with xid 0x12345678 and the broadcast flag.
fn clientMessage(buf: *[reply_len]u8, kind: MessageType) void {
    @memset(buf, 0);
    buf[0] = 1;
    buf[1] = 1;
    buf[2] = 6;
    @memcpy(buf[4..8], &[_]u8{ 0x12, 0x34, 0x56, 0x78 });
    buf[10] = 0x80;
    @memcpy(buf[28..34], &client_mac);
    @memcpy(buf[236..240], &cookie);
    @memcpy(buf[240..244], &[_]u8{ 53, 1, @backingInt(kind), 255 });
}

/// The Ethernet frame the station broadcasts for client message `kind`.
fn clientFrame(buf: []u8, kind: MessageType, port: u16) usize {
    clientMessage(buf[eth.headers..][0..reply_len], kind);
    return eth.wrap(buf, .{
        .src_mac = client_mac,
        .dst_mac = @splat(0xFF),
        .src_ip = .{ 0, 0, 0, 0 },
        .dst_ip = @splat(0xFF),
        .src_port = client_port,
        .dst_port = port,
    }, reply_len);
}

/// Runs `kind` through answerFrame and returns the reply's BOOTP bytes.
fn answer(out: *[frame.frame_size]u8, kind: MessageType) ![]const u8 {
    var buf: [eth.headers + reply_len]u8 = undefined;
    const len = clientFrame(&buf, kind, server_port);
    try std.testing.expect(answerFrame(out, buf[0..len]));
    const got = try frame.parse(out);
    try std.testing.expectEqual(frame.Interface.sta, got.header.interface);
    try std.testing.expectEqualSlices(u8, &(@as([6]u8, @splat(0xFF))), got.payload[0..6]);
    const dgram = eth.udp(got.payload).?;
    try std.testing.expectEqual(server_port, dgram.src_port);
    try std.testing.expectEqual(client_port, dgram.dst_port);
    return dgram.data;
}

test "the message type is read from option 53" {
    var buf: [reply_len]u8 = undefined;
    clientMessage(&buf, .discover);
    try std.testing.expectEqual(MessageType.discover, messageType(&buf).?);
    buf[236] = 0;
    try std.testing.expect(messageType(&buf) == null);
}

test "a DISCOVER gets an OFFER of the fixed lease" {
    var out: [frame.frame_size]u8 = undefined;
    const data = try answer(&out, .discover);
    try std.testing.expectEqual(@as(u8, 2), data[0]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x12, 0x34, 0x56, 0x78 }, data[4..8]);
    try std.testing.expectEqualSlices(u8, &lease_ip, data[16..20]);
    try std.testing.expectEqualSlices(u8, &client_mac, data[28..34]);
    try std.testing.expectEqual(MessageType.offer, messageType(data).?);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 54, 4, 192, 168, 4, 1 }, data[243..249]);
}

test "a REQUEST gets an ACK" {
    var out: [frame.frame_size]u8 = undefined;
    const data = try answer(&out, .request);
    try std.testing.expectEqual(MessageType.ack, messageType(data).?);
}

test "other UDP traffic gets no answer" {
    var buf: [eth.headers + reply_len]u8 = undefined;
    var out: [frame.frame_size]u8 = undefined;
    const len = clientFrame(&buf, .discover, 53);
    try std.testing.expect(!answerFrame(&out, buf[0..len]));
    const ack_len = clientFrame(&buf, .ack, server_port);
    try std.testing.expect(!answerFrame(&out, buf[0..ack_len]));
}

test "the link queues the OFFER for a station DISCOVER" {
    var link: Link = .{ .caps_seen = true };
    var buf: [eth.headers + reply_len]u8 = undefined;
    const len = clientFrame(&buf, .discover, server_port);
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    try frame.build(&sent, .{ .interface = .sta }, buf[0..len]);
    for (sent, &got) |byte, *o| {
        o.* = link.exchange(byte);
    }
    try std.testing.expect(link.dataReady());
    frame.filler(&sent);
    for (sent, &got) |byte, *o| {
        o.* = link.exchange(byte);
    }
    const parsed = try frame.parse(&got);
    try std.testing.expectEqual(frame.Interface.sta, parsed.header.interface);
    const dgram = eth.udp(parsed.payload).?;
    try std.testing.expectEqual(MessageType.offer, messageType(dgram.data).?);
}
