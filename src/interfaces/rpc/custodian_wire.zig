//! Bench custodian lease & takeover RPC contract (`CAP_CUSTODIAN`).
const std = @import("std");

const custodian = @import("custodian.zig");
const ra8_host = @import("ra8_host");
const session_server = @import("session/server.zig");

pub const capability: u32 = 1 << 25;
pub const event_topic: u16 = 0x0186;

pub const Method = enum(u16) {
    overview = 0x01C0,
    take = 0x01C1,
    extend = 0x01C2,
    release = 0x01C3,
    cancel_wait = 0x01C4,
};

pub const OverviewArgs = struct {
    board_id: []const u8,
    pub const max_len = .{ .board_id = 128 };
};

pub const TakeArgs = struct {
    board_id: []const u8,
    duration_seconds: i32,
    why: []const u8,
    halt_preserved_human: u8,
    pub const max_len = .{ .board_id = 128, .why = 256 };
};

pub const ExtendArgs = struct {
    board_id: []const u8,
    duration_seconds: i32,
    pub const max_len = .{ .board_id = 128 };
};

pub const ReleaseArgs = struct {
    board_id: []const u8,
    pub const max_len = .{ .board_id = 128 };
};

pub const CancelWaitArgs = struct {
    board_id: []const u8,
    waiter_id: []const u8,
    expected_version: u64,
    pub const max_len = .{ .board_id = 128, .waiter_id = 64 };
};

pub const JsonText = struct {
    json: []const u8,
    pub const max_len = .{ .json = 65_536 };
};

pub const Event = struct {
    kind: u8,
    board_id: []const u8,
    json: []const u8,
    pub const max_len = .{ .board_id = 128, .json = 16_384 };
};

pub const codes = struct {
    pub const unavailable: u16 = 0x01C0;
    pub const busy: u16 = 0x01C1;
    pub const stale: u16 = 0x01C2;
};

const custodian_rpc = custodian;
const wire = @This();
const Context = session_server.Context;

test "custodian_wire constants and bridge lease state transitions match contract" {
    try std.testing.expectEqual(@as(u32, 1 << 25), wire.capability);
    try std.testing.expectEqual(@as(u16, 0x0186), wire.event_topic);
    try std.testing.expectEqual(@as(u16, 0x01C0), @backingInt(wire.Method.overview));
    try std.testing.expectEqual(@as(u16, 0x01C1), @backingInt(wire.Method.take));
    try std.testing.expectEqual(@as(u16, 0x01C2), @backingInt(wire.Method.extend));
    try std.testing.expectEqual(@as(u16, 0x01C3), @backingInt(wire.Method.release));
    try std.testing.expectEqual(@as(u16, 0x01C4), @backingInt(wire.Method.cancel_wait));

    var client = try ra8_host.custodian.Client.init(std.testing.allocator, std.testing.io, .{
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
