//! The scripted station side of the C6 model: the one access point the
//! station joins, the addresses it reports and the events it raises.
//!
//! Values follow ra8-firmware's host-test model
//! (tests/mocks/inc/ra8_c6_model.h): station MAC 09:08:07:06:05:04, AP
//! "benc" at 02:03:04:05:06:07 on channel 6 with RSSI -55 dBm, and
//! WIFI_EVENT_STA_START (2) after the station starts. Field numbers follow
//! esp-hosted-mcu v2.12.12 common/proto/esp_hosted_rpc.proto.
const std = @import("std");

const event = @import("event.zig");
const frame = @import("frame.zig");
const Link = @import("link.zig").Link;
const rpc = @import("rpc.zig");
const scan = @import("scan.zig");

pub const Error = event.Error;

pub const Id = struct {
    const req_mac: u32 = 257;
    pub const req_start: u32 = 280;
    const req_connect: u32 = 282;
    const req_ap_info: u32 = 294;
    const event_no_args: u32 = 773;
    const event_connected: u32 = 775;
};

pub const mac = [6]u8{ 9, 8, 7, 6, 5, 4 };
pub const bssid = [6]u8{ 2, 3, 4, 5, 6, 7 };
pub const ssid: []const u8 = "benc";
pub const channel: u32 = 6;
pub const rssi: i32 = -55;
/// WIFI_EVENT_STA_START.
const sta_start: u32 = 2;

const wire_varint: u3 = 0;

fn unsigned(w: *event.Writer, number: u32, value: u32) Error!void {
    try w.key(number, wire_varint);
    try w.varint(value);
}

/// int32 fields go on the wire sign-extended to 64 bits.
fn signed(w: *event.Writer, number: u32, value: i32) Error!void {
    try w.key(number, wire_varint);
    try w.varint(@bitCast(@as(i64, value)));
}

/// Writes the response body for request `id`; false when it isn't one of
/// the station requests with a body.
pub fn body(w: *event.Writer, id: u32) Error!bool {
    switch (id) {
        Id.req_mac => try w.field(1, &mac),
        Id.req_ap_info => try apInfo(w),
        else => return scan.body(w, id),
    }
    return true;
}

/// Writes a `wifi_ap_record` for the scripted access point.
pub fn apRecord(w: *event.Writer) Error!void {
    try w.field(1, &bssid);
    try w.field(2, ssid);
    try unsigned(w, 3, channel);
    try signed(w, 5, rssi);
}

fn apInfo(w: *event.Writer) Error!void {
    var buf: [48]u8 = undefined;
    var record: event.Writer = .{ .buf = &buf };
    try apRecord(&record);
    try w.field(2, record.written());
}

/// The event that follows the answer to request `id`, if any.
pub fn followUp(id: u32) ?u32 {
    return switch (id) {
        Id.req_start => Id.event_no_args,
        Id.req_connect => Id.event_connected,
        scan.Id.req_start => scan.Id.event_done,
        else => null,
    };
}

/// Writes the body of event `id` (WifiEventNoArgs, StaConnected or
/// StaScanDone).
pub fn eventBody(w: *event.Writer, id: u32) Error!void {
    if (id == scan.Id.event_done) return scan.eventBody(w);
    if (id == Id.event_no_args) return unsigned(w, 2, sta_start);
    var buf: [48]u8 = undefined;
    var inner: event.Writer = .{ .buf = &buf };
    try inner.field(1, ssid);
    try unsigned(&inner, 2, @intCast(ssid.len));
    try inner.field(3, &bssid);
    try unsigned(&inner, 4, channel);
    try w.field(2, inner.written());
}

/// Builds the serial frame carrying event `id` on endpoint RPCEvt.
pub fn eventFrame(out: *[frame.frame_size]u8, id: u32) Error!void {
    var body_buf: [64]u8 = undefined;
    var b: event.Writer = .{ .buf = &body_buf };
    try eventBody(&b, id);
    var proto_buf: [96]u8 = undefined;
    var proto: event.Writer = .{ .buf = &proto_buf };
    try event.rpc(&proto, .event, id, b.written());
    var payload_buf: [128]u8 = undefined;
    var payload: event.Writer = .{ .buf = &payload_buf };
    try event.envelope(&payload, event.endpoint_event, proto.written());
    try frame.build(out, .{ .interface = .serial, .if_num = 0 }, payload.written());
}

const caps = [_]u8{ 0x22, 15, 0x44, 1, 0, 0x45, 1, 0x0D, 0x46, 1, 0, 0x47, 1, 80, 0x48, 1, 60 };

/// One decoded protobuf field: its varint value or its bytes.
const Field = struct { number: u64, value: u64 = 0, bytes: []const u8 = &.{} };

fn fields(buf: []const u8, out: []Field) !usize {
    var r: rpc.Reader = .{ .buf = buf };
    var n: usize = 0;
    while (!r.done()) : (n += 1) {
        const key = try r.varint();
        out[n] = .{ .number = key >> 3 };
        switch (@as(u3, @truncate(key))) {
            0 => out[n].value = try r.varint(),
            2 => out[n].bytes = try r.bytes(),
            else => return error.TestUnexpectedResult,
        }
    }
    return n;
}

fn request(buf: []u8, id: u32, uid: u32) ![]const u8 {
    var proto_buf: [32]u8 = undefined;
    var proto: event.Writer = .{ .buf = &proto_buf };
    try proto.key(1, 0);
    try proto.varint(@backingInt(event.Kind.request));
    try proto.key(2, 0);
    try proto.varint(id);
    try proto.key(3, 0);
    try proto.varint(uid);
    try proto.field(id, &.{});
    var payload: event.Writer = .{ .buf = buf };
    try event.envelope(&payload, event.endpoint_response, proto.written());
    return payload.written();
}

fn clock(link: *Link, sent: *const [frame.frame_size]u8, got: *[frame.frame_size]u8) void {
    for (sent, got) |byte, *out| {
        out.* = link.exchange(byte);
    }
}

/// The msg_id of the RPC carried by a frame the link sent.
fn msgId(got: *const [frame.frame_size]u8) !u64 {
    var list: [8]Field = undefined;
    const n = try fields(rpc.tlvData((try frame.parse(got)).payload).?, &list);
    for (list[0..n]) |f| {
        if (f.number == 2) return f.value;
    }
    return error.TestUnexpectedResult;
}

test "GetMACAddress answers the scripted station address" {
    var buf: [64]u8 = undefined;
    var w: event.Writer = .{ .buf = &buf };
    try std.testing.expect(try body(&w, Id.req_mac));
    var list: [4]Field = undefined;
    try std.testing.expectEqual(@as(usize, 1), try fields(w.written(), &list));
    try std.testing.expectEqualSlices(u8, &mac, list[0].bytes);
}

test "WifiStaGetApInfo carries the scripted access point record" {
    var buf: [64]u8 = undefined;
    var w: event.Writer = .{ .buf = &buf };
    try std.testing.expect(try body(&w, Id.req_ap_info));
    var outer: [2]Field = undefined;
    _ = try fields(w.written(), &outer);
    try std.testing.expectEqual(@as(u64, 2), outer[0].number);
    var record: [4]Field = undefined;
    try std.testing.expectEqual(@as(usize, 4), try fields(outer[0].bytes, &record));
    try std.testing.expectEqualSlices(u8, &bssid, record[0].bytes);
    try std.testing.expectEqualSlices(u8, "benc", record[1].bytes);
    try std.testing.expectEqual(@as(u64, 6), record[2].value);
    try std.testing.expectEqual(@as(i64, -55), @as(i64, @bitCast(record[3].value)));
    try std.testing.expect(!try body(&w, 999));
}

test "station start and connect raise their events" {
    try std.testing.expectEqual(@as(?u32, Id.event_no_args), followUp(Id.req_start));
    try std.testing.expectEqual(@as(?u32, Id.event_connected), followUp(Id.req_connect));
    try std.testing.expectEqual(@as(?u32, null), followUp(Id.req_mac));

    var out: [frame.frame_size]u8 = undefined;
    try eventFrame(&out, Id.event_connected);
    const got = try frame.parse(&out);
    try std.testing.expectEqualSlices(u8, "RPCEvt", got.payload[3..9]);
    var list: [4]Field = undefined;
    const n = try fields(rpc.tlvData(got.payload).?, &list);
    try std.testing.expectEqual(@as(u64, 3), list[0].value);
    try std.testing.expectEqual(@as(u64, 775), list[1].value);
    var body_fields: [2]Field = undefined;
    _ = try fields(list[n - 1].bytes, &body_fields);
    var inner: [4]Field = undefined;
    _ = try fields(body_fields[0].bytes, &inner);
    try std.testing.expectEqualSlices(u8, "benc", inner[0].bytes);
    try std.testing.expectEqual(@as(u64, 4), inner[1].value);
    try std.testing.expectEqual(@as(u64, 6), inner[3].value);
}

test "the link sends the WifiStart answer and then STA_START" {
    var link: Link = .{};
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    var buf: [64]u8 = undefined;
    try frame.build(&sent, .{ .interface = .priv }, &caps);
    clock(&link, &sent, &got);
    frame.filler(&sent);
    clock(&link, &sent, &got);
    try std.testing.expect(!link.dataReady());

    try frame.build(&sent, .{ .interface = .serial }, try request(&buf, Id.req_start, 3));
    clock(&link, &sent, &got);
    try std.testing.expect(link.dataReady());
    frame.filler(&sent);
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u64, 536), try msgId(&got));
    try std.testing.expect(link.dataReady());
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u64, 773), try msgId(&got));
    try std.testing.expect(!link.dataReady());
}
