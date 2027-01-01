//! Listener handle and Slowloris-resistant slot selection for `serve/mux.zig` (`RA8EMU-1632`).
const std = @import("std");

const auth_rate = @import("auth_rate.zig");
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;

pub const ServerHandle = union(enum) {
    unix: *sock_unix.Listener,
    tcp: *std.Io.net.Server,

    pub fn ready(self: ServerHandle, io: std.Io, wait_ms: i32) !bool {
        return switch (self) {
            .unix => |u| (try sock_unix.wait(io, u.handle(), wait_ms)).any(),
            .tcp => |t| (try sock_ready.wait(io, t.socket.handle, wait_ms)).any(),
        };
    }

    pub fn accept(self: ServerHandle, io: std.Io) !std.Io.net.Stream {
        return switch (self) {
            .unix => |u| u.accept(io),
            .tcp => |t| t.accept(io),
        };
    }
};

pub const SlotPick = struct { idx: usize, reserved_human: bool };

pub fn findPerIpEviction(
    peers: anytype,
    addr: std.Io.net.IpAddress,
    cap: usize,
) ?usize {
    const key = auth_rate.IpKey.fromAddress(addr);
    var count: usize = 0;
    var oldest_idx: ?usize = null;
    var oldest_ns: i96 = std.math.maxInt(i96);
    for (peers, 0..) |peer, i| {
        if (!peer.active or peer.phase != .handshake or peer.is_unix) continue;
        if (!auth_rate.IpKey.fromAddress(peer.peer_addr).eql(key)) continue;
        count += 1;
        if (peer.accepted_ns < oldest_ns) {
            oldest_ns = peer.accepted_ns;
            oldest_idx = i;
        }
    }
    return if (count >= cap) oldest_idx else null;
}

pub fn pickSlotOrEviction(peers: anytype, human_slots: usize) union(enum) {
    free: SlotPick,
    evict: usize,
    full: void,
} {
    for (human_slots..peers.len) |i| {
        if (!peers[i].active) return .{ .free = .{ .idx = i, .reserved_human = false } };
    }
    for (0..human_slots) |i| {
        if (!peers[i].active) return .{ .free = .{ .idx = i, .reserved_human = true } };
    }
    var oldest_idx: ?usize = null;
    var oldest_ns: i96 = std.math.maxInt(i96);
    for (peers, 0..) |peer, i| {
        if (!peer.active or peer.phase != .handshake) continue;
        if (peer.accepted_ns < oldest_ns) {
            oldest_ns = peer.accepted_ns;
            oldest_idx = i;
        }
    }
    return if (oldest_idx) |idx| .{ .evict = idx } else .full;
}
