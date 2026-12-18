//! Whether gdb sent an interrupt (0x03) while a resume runs.
//!
//! The session asks between run chunks (src/session/session.zig, `Poll`).
//! The check peeks at the connection without waiting. An interrupt byte is
//! taken; anything else is left for the packet reader once the run stops.
const std = @import("std");

const debug_session = @import("ra8_session").session;
const packet = @import("packet.zig");
const sock_ready = @import("ra8_host").sock.ready;

/// Instructions per run chunk under gdb: small enough that an interrupt
/// lands promptly, large enough that polling costs nothing measurable.
pub const chunk: usize = 200_000;

pub const Socket = struct {
    handle: std.posix.socket_t,
    io: std.Io,

    pub fn poll(self: *Socket) debug_session.Poll {
        return .{ .context = self, .check = check };
    }

    fn check(context: *anyopaque) bool {
        const self: *Socket = @ptrCast(@alignCast(context));
        const ready = sock_ready.wait(self.io, self.handle, 0) catch return false;
        if (!ready.any()) return false;
        var byte: [1]u8 = undefined;
        // A lost control stream must end the run so serve can close the connection.
        const peeked = sock_ready.takeByte(self.io, self.handle, &byte, true) orelse return true;
        if (peeked == 0) return true;
        if (byte[0] != packet.interrupt) return false;
        _ = sock_ready.takeByte(self.io, self.handle, &byte, false) orelse return true;
        return true;
    }
};

test "interrupt poll consumes 03 once and preserves an ordinary GDB packet" {
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    const client = try listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
    defer client.close(std.testing.io);
    try std.testing.expect((try sock_ready.wait(std.testing.io, listener.socket.handle, 1000)).any());
    const peer = try listener.accept(std.testing.io);
    defer peer.close(std.testing.io);
    var socket: Socket = .{ .handle = peer.socket.handle, .io = std.testing.io };
    const check = socket.poll();
    try std.testing.expect(!check.check(check.context));
    try sock_ready.sendAll(std.testing.io, client.socket.handle, "\x03$?#3f", 1000);
    try std.testing.expect((try sock_ready.wait(std.testing.io, peer.socket.handle, 1000)).readable);
    try std.testing.expect(check.check(check.context));
    for (0..16) |_| {
        try std.testing.expect(!check.check(check.context));
    }
    for ("$?#3f") |expected| {
        var byte: [1]u8 = undefined;
        try std.testing.expectEqual(
            @as(?usize, 1),
            sock_ready.takeByte(std.testing.io, peer.socket.handle, &byte, false),
        );
        try std.testing.expectEqual(expected, byte[0]);
    }
    try std.testing.expect(!check.check(check.context));
}

test "debugger EOF requests a halt instead of leaving a continue running forever" {
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    const client = try listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
    var client_live = true;
    defer if (client_live) client.close(std.testing.io);
    const peer = try listener.accept(std.testing.io);
    defer peer.close(std.testing.io);
    var socket: Socket = .{ .handle = peer.socket.handle, .io = std.testing.io };
    const check = socket.poll();
    client.close(std.testing.io);
    client_live = false;
    try std.testing.expect((try sock_ready.wait(std.testing.io, peer.socket.handle, 1000)).any());
    try std.testing.expect(check.check(check.context));
}
