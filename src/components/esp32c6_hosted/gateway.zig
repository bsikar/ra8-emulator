//! The access point's gateway, as the C6 station sees it.
//!
//! After the DHCP lease the firmware pings its gateway to prove the link
//! carries traffic. The model answers for 192.168.4.1 (the DHCP server's
//! address) the way the bench AP does: ARP requests for it get the BSSID,
//! and ICMP echo requests to it get an echo reply with the same payload.
const std = @import("std");

const dhcp = @import("dhcp.zig");
const eth = @import("eth.zig");
const frame = @import("frame.zig");
const station = @import("station.zig");

const ethertype_arp: u16 = 0x0806;
const arp_len: usize = 28;
const proto_icmp: u8 = 1;
const echo_request: u8 = 8;
const echo_reply: u8 = 0;
const gateway_ip = dhcp.server_ip;

/// Builds the sta frame the gateway sends back for Ethernet frame
/// `ethernet`; false when the gateway does not answer it.
pub fn answerFrame(out: *[frame.frame_size]u8, ethernet: []const u8) bool {
    if (ethernet.len < eth.eth_header) return false;
    var buf: [frame.max_payload]u8 = undefined;
    const len = switch (be16(ethernet[12..14])) {
        ethertype_arp => arpReply(&buf, ethernet),
        eth.ethertype_ipv4 => echoReply(&buf, ethernet),
        else => null,
    } orelse return false;
    frame.build(out, .{ .interface = .sta, .if_num = 0 }, buf[0..len]) catch return false;
    return true;
}

/// The ARP reply for a request asking who has the gateway address.
fn arpReply(out: []u8, ethernet: []const u8) ?usize {
    if (ethernet.len < eth.eth_header + arp_len) return null;
    const req = ethernet[eth.eth_header..][0..arp_len];
    if (be16(req[0..2]) != 1 or be16(req[2..4]) != eth.ethertype_ipv4) return null;
    if (req[4] != 6 or req[5] != 4 or be16(req[6..8]) != 1) return null;
    if (!std.mem.eql(u8, req[24..28], &gateway_ip)) return null;
    const len = eth.eth_header + arp_len;
    if (out.len < len) return null;
    @memcpy(out[0..6], req[8..14]);
    @memcpy(out[6..12], &station.bssid);
    std.mem.writeInt(u16, out[12..14], ethertype_arp, .big);
    const rep = out[eth.eth_header..][0..arp_len];
    @memcpy(rep[0..6], req[0..6]);
    std.mem.writeInt(u16, rep[6..8], 2, .big);
    @memcpy(rep[8..14], &station.bssid);
    @memcpy(rep[14..18], &gateway_ip);
    @memcpy(rep[18..24], req[8..14]);
    @memcpy(rep[24..28], req[14..18]);
    return len;
}

/// The echo reply for an ICMP echo request addressed to the gateway.
fn echoReply(out: []u8, ethernet: []const u8) ?usize {
    if (ethernet.len < eth.eth_header + eth.ip_header) return null;
    const ip = ethernet[eth.eth_header..];
    if (ip[0] >> 4 != 4 or ip[9] != proto_icmp) return null;
    if (!std.mem.eql(u8, ip[16..20], &gateway_ip)) return null;
    const ihl: usize = @as(usize, ip[0] & 0xF) * 4;
    const total: usize = be16(ip[2..4]);
    if (ihl < eth.ip_header or total < ihl + 8 or total > ip.len) return null;
    if (be16(ip[6..8]) & 0x3FFF != 0) return null;
    if (eth.fold(eth.sum(0, ip[0..ihl])) != 0) return null;
    if (ip[ihl] != echo_request or ip[ihl + 1] != 0) return null;
    if (eth.fold(eth.sum(0, ip[ihl..total])) != 0) return null;
    const len = eth.eth_header + total;
    if (out.len < len) return null;
    @memcpy(out[0..len], ethernet[0..len]);
    @memcpy(out[0..6], ethernet[6..12]);
    @memcpy(out[6..12], &station.bssid);
    const rip = out[eth.eth_header..][0..total];
    @memcpy(rip[12..16], ip[16..20]);
    @memcpy(rip[16..20], ip[12..16]);
    rip[8] = 64;
    std.mem.writeInt(u16, rip[10..12], 0, .big);
    std.mem.writeInt(u16, rip[10..12], eth.fold(eth.sum(0, rip[0..ihl])), .big);
    const icmp = rip[ihl..total];
    icmp[0] = echo_reply;
    std.mem.writeInt(u16, icmp[2..4], 0, .big);
    std.mem.writeInt(u16, icmp[2..4], eth.fold(eth.sum(0, icmp)), .big);
    return len;
}

fn be16(bytes: *const [2]u8) u16 {
    return std.mem.readInt(u16, bytes, .big);
}

const client_mac = [6]u8{ 9, 8, 7, 6, 5, 4 };
const client_ip = [4]u8{ 192, 168, 4, 2 };
const payload = "ra8-c6-ping";

/// An ARP request from the station asking who has `target`.
fn arpRequest(buf: *[eth.eth_header + arp_len]u8, target: [4]u8) void {
    @memset(buf, 0);
    @memset(buf[0..6], 0xFF);
    @memcpy(buf[6..12], &client_mac);
    std.mem.writeInt(u16, buf[12..14], ethertype_arp, .big);
    const a = buf[eth.eth_header..];
    @memcpy(a[0..8], &[_]u8{ 0, 1, 8, 0, 6, 4, 0, 1 });
    @memcpy(a[8..14], &client_mac);
    @memcpy(a[14..18], &client_ip);
    @memcpy(a[24..28], &target);
}

const echo_len = eth.eth_header + eth.ip_header + 8 + payload.len;

/// An ICMP echo request from the station to `target`, id 0x0102 seq 3.
fn echoRequest(buf: *[echo_len]u8, target: [4]u8) void {
    @memcpy(buf[0..6], &station.bssid);
    @memcpy(buf[6..12], &client_mac);
    std.mem.writeInt(u16, buf[12..14], eth.ethertype_ipv4, .big);
    const ip = buf[eth.eth_header..];
    @memset(ip[0..eth.ip_header], 0);
    ip[0] = 0x45;
    std.mem.writeInt(u16, ip[2..4], @intCast(ip.len), .big);
    ip[8] = 128;
    ip[9] = proto_icmp;
    @memcpy(ip[12..16], &client_ip);
    @memcpy(ip[16..20], &target);
    std.mem.writeInt(u16, ip[10..12], eth.fold(eth.sum(0, ip[0..eth.ip_header])), .big);
    const icmp = ip[eth.ip_header..];
    @memcpy(icmp[0..8], &[_]u8{ echo_request, 0, 0, 0, 1, 2, 0, 3 });
    @memcpy(icmp[8..], payload);
    std.mem.writeInt(u16, icmp[2..4], eth.fold(eth.sum(0, icmp)), .big);
}

test "an ARP request for the gateway gets the BSSID" {
    var req: [eth.eth_header + arp_len]u8 = undefined;
    arpRequest(&req, gateway_ip);
    var out: [frame.frame_size]u8 = undefined;
    try std.testing.expect(answerFrame(&out, &req));
    const got = try frame.parse(&out);
    try std.testing.expectEqual(frame.Interface.sta, got.header.interface);
    const p = got.payload;
    try std.testing.expectEqualSlices(u8, &client_mac, p[0..6]);
    try std.testing.expectEqualSlices(u8, &station.bssid, p[6..12]);
    const a = p[eth.eth_header..];
    try std.testing.expectEqual(@as(u8, 2), a[7]);
    try std.testing.expectEqualSlices(u8, &station.bssid, a[8..14]);
    try std.testing.expectEqualSlices(u8, &gateway_ip, a[14..18]);
    try std.testing.expectEqualSlices(u8, &client_mac, a[18..24]);
    try std.testing.expectEqualSlices(u8, &client_ip, a[24..28]);
}

test "an ARP probe for another address gets no answer" {
    var req: [eth.eth_header + arp_len]u8 = undefined;
    arpRequest(&req, client_ip);
    var out: [frame.frame_size]u8 = undefined;
    try std.testing.expect(!answerFrame(&out, &req));
}

test "a ping to the gateway gets an echo reply with valid checksums" {
    var req: [echo_len]u8 = undefined;
    echoRequest(&req, gateway_ip);
    var out: [frame.frame_size]u8 = undefined;
    try std.testing.expect(answerFrame(&out, &req));
    const got = try frame.parse(&out);
    const p = got.payload;
    try std.testing.expectEqual(@as(usize, echo_len), p.len);
    try std.testing.expectEqualSlices(u8, &client_mac, p[0..6]);
    try std.testing.expectEqualSlices(u8, &station.bssid, p[6..12]);
    const ip = p[eth.eth_header..];
    try std.testing.expectEqualSlices(u8, &gateway_ip, ip[12..16]);
    try std.testing.expectEqualSlices(u8, &client_ip, ip[16..20]);
    try std.testing.expectEqual(@as(u16, 0), eth.fold(eth.sum(0, ip[0..eth.ip_header])));
    const icmp = ip[eth.ip_header..];
    try std.testing.expectEqual(echo_reply, icmp[0]);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 0, 3 }, icmp[4..8]);
    try std.testing.expectEqualSlices(u8, payload, icmp[8..]);
    try std.testing.expectEqual(@as(u16, 0), eth.fold(eth.sum(0, icmp)));
}

test "a ping to another host gets no answer" {
    var req: [echo_len]u8 = undefined;
    echoRequest(&req, .{ 8, 8, 8, 8 });
    var out: [frame.frame_size]u8 = undefined;
    try std.testing.expect(!answerFrame(&out, &req));
}

test "fragmented or corrupt pings to the gateway are ignored" {
    var base: [echo_len]u8 = undefined;
    echoRequest(&base, gateway_ip);
    var out: [frame.frame_size]u8 = undefined;

    var bad_ip = base;
    bad_ip[eth.eth_header + 10] ^= 1;
    try std.testing.expect(!answerFrame(&out, &bad_ip));

    var bad_icmp = base;
    bad_icmp[echo_len - 1] ^= 1;
    try std.testing.expect(!answerFrame(&out, &bad_icmp));

    var frag = base;
    frag[eth.eth_header + 6] = 0x20;
    std.mem.writeInt(u16, frag[eth.eth_header + 10 ..][0..2], 0, .big);
    std.mem.writeInt(u16, frag[eth.eth_header + 10 ..][0..2], eth.fold(eth.sum(0, frag[eth.eth_header..][0..eth.ip_header])), .big);
    try std.testing.expect(!answerFrame(&out, &frag));

    var bad_code = base;
    bad_code[eth.eth_header + eth.ip_header + 1] = 1;
    std.mem.writeInt(u16, bad_code[eth.eth_header + eth.ip_header + 2 ..][0..2], 0, .big);
    std.mem.writeInt(u16, bad_code[eth.eth_header + eth.ip_header + 2 ..][0..2], eth.fold(eth.sum(0, bad_code[eth.eth_header + eth.ip_header ..])), .big);
    try std.testing.expect(!answerFrame(&out, &bad_code));
}
