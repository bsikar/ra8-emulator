const std = @import("std");

const ra8 = @import("ra8");

const custodian_rpc = ra8.rpc.custodian;
const wire = ra8.rpc.custodian_wire;
const Context = ra8.rpc.session.server.Context;

test "custodian_wire constants and bridge lease state transitions match contract" {
    try std.testing.expectEqual(@as(u32, 1 << 25), wire.capability);
    try std.testing.expectEqual(@as(u16, 0x0186), wire.event_topic);
    try std.testing.expectEqual(@as(u16, 0x01C0), @backingInt(wire.Method.overview));
    try std.testing.expectEqual(@as(u16, 0x01C1), @backingInt(wire.Method.take));
    try std.testing.expectEqual(@as(u16, 0x01C2), @backingInt(wire.Method.extend));
    try std.testing.expectEqual(@as(u16, 0x01C3), @backingInt(wire.Method.release));
    try std.testing.expectEqual(@as(u16, 0x01C4), @backingInt(wire.Method.cancel_wait));

    var client = try ra8.host.custodian.Client.init(std.testing.allocator, std.testing.io, .{
        .url = "http://127.0.0.1:19999",
    });
    defer client.deinit();
    var bridge: custodian_rpc.Bridge = .{ .client = &client, .io = std.testing.io };
    bridge.setActiveLease("ra8p1-0", 7);
    try std.testing.expectEqualStrings("ra8p1-0", bridge.active_board_buf[0..bridge.active_board_len]);
    try std.testing.expectEqual(@as(u64, 7), bridge.active_token);

    bridge.noteControllerDisconnected();
    try std.testing.expect(bridge.disconnected_since_ns != null);
    bridge.noteControllerAlive(true);
    try std.testing.expect(bridge.disconnected_since_ns == null);

    var scratch: [256]u8 = undefined;
    var ctx: Context = .{ .scratch = &scratch };
    const no_cust = custodian_rpc.overview(&ctx, .{ .board_id = "" });
    try std.testing.expect(no_cust == .err);
    try std.testing.expectEqual(wire.codes.unavailable, @backingInt(no_cust.err));
}
