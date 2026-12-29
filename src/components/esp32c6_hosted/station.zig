//! The scripted station side of the C6 model: the one access point the
//! station joins, the addresses it reports and the events it raises.
//!
//! Values follow ra8-firmware's host-test model
//! (libs/net/fw_c6link): station MAC 09:08:07:06:05:04, AP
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
    pub const req_stop: u32 = 281;
    pub const req_connect: u32 = 282;
    pub const req_disconnect: u32 = 283;
    pub const req_set_config: u32 = 284;
    const req_ap_info: u32 = 294;
    pub const event_no_args: u32 = 773;
    pub const event_connected: u32 = 775;
    pub const event_disconnected: u32 = 776;
};

pub const mac = [6]u8{ 9, 8, 7, 6, 5, 4 };
pub const bssid = [6]u8{ 2, 3, 4, 5, 6, 7 };
pub const ssid: []const u8 = "benc";
pub const channel: u32 = 6;
pub const rssi: i32 = -55;
/// WIFI_EVENT_STA_START / WIFI_EVENT_STA_STOP.
pub const sta_start: u32 = 2;
pub const sta_stop: u32 = 3;
/// WIFI_REASON_ASSOC_LEAVE.
const reason_assoc_leave: u32 = 8;

fn defaultSsidBuf() [32]u8 {
    var buf: [32]u8 = @splat(0);
    @memcpy(buf[0..ssid.len], ssid);
    return buf;
}

pub const State = struct {
    ssid_buf: [32]u8 = defaultSsidBuf(),
    ssid_len: u8 = @intCast(ssid.len),
    started: bool = false,
    connected: bool = false,

    pub fn currentSsid(self: *const State) []const u8 {
        return self.ssid_buf[0..@min(@as(usize, self.ssid_len), self.ssid_buf.len)];
    }

    pub fn setSsid(self: *State, raw: []const u8) void {
        const trimmed = std.mem.trimEnd(u8, raw, "\x00");
        const take = @min(trimmed.len, self.ssid_buf.len);
        @memset(&self.ssid_buf, 0);
        @memcpy(self.ssid_buf[0..take], trimmed[0..take]);
        self.ssid_len = @intCast(take);
    }
};

pub const FollowUp = struct {
    event_id: u32,
    no_args_code: u32 = sta_start,
};

fn findBytesField(buf: []const u8, target_field: u32) ?[]const u8 {
    var r: rpc.Reader = .{ .buf = buf };
    while (!r.done()) {
        const key = r.varint() catch return null;
        const number = key >> 3;
        const wire: u3 = @truncate(key);
        if (wire == 2 and number == target_field) return r.bytes() catch null;
        r.skip(wire) catch return null;
    }
    return null;
}

/// Extract STA SSID from Rpc_Req_WifiSetConfig (field 2 = WifiConfig -> field 2 = WifiStaConfig -> field 1 = ssid).
pub fn parseSetConfigSsid(payload: []const u8) ?[]const u8 {
    const cfg = findBytesField(payload, 2) orelse return null;
    const sta = findBytesField(cfg, 2) orelse return null;
    const raw = findBytesField(sta, 1) orelse return null;
    const trimmed = std.mem.trimEnd(u8, raw, "\x00");
    return if (trimmed.len > 0) trimmed else null;
}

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
    const default_state: State = .{};
    return bodyWithState(w, id, &default_state);
}

pub fn bodyWithState(w: *event.Writer, id: u32, st: *const State) Error!bool {
    switch (id) {
        Id.req_mac => try w.field(1, &mac),
        Id.req_ap_info => try apInfo(w, st.currentSsid()),
        else => return scan.body(w, id),
    }
    return true;
}

/// Writes a `wifi_ap_record` for the scripted access point.
pub fn apRecord(w: *event.Writer) Error!void {
    return apRecordSsid(w, ssid);
}

fn apRecordSsid(w: *event.Writer, current_ssid: []const u8) Error!void {
    try w.field(1, &bssid);
    try w.field(2, current_ssid);
    try unsigned(w, 3, channel);
    try signed(w, 5, rssi);
}

fn apInfo(w: *event.Writer, current_ssid: []const u8) Error!void {
    var buf: [64]u8 = undefined;
    var record: event.Writer = .{ .buf = &buf };
    try apRecordSsid(&record, current_ssid);
    try w.field(2, record.written());
}

/// The follow-up event triggered by request `id`, if any.
pub fn followUpFor(id: u32) ?FollowUp {
    return switch (id) {
        Id.req_start => .{ .event_id = Id.event_no_args, .no_args_code = sta_start },
        Id.req_stop => .{ .event_id = Id.event_no_args, .no_args_code = sta_stop },
        Id.req_connect => .{ .event_id = Id.event_connected },
        Id.req_disconnect => .{ .event_id = Id.event_disconnected },
        scan.Id.req_start => .{ .event_id = scan.Id.event_done },
        else => null,
    };
}

/// The event id that follows the answer to request `id`, if any.
pub fn followUp(id: u32) ?u32 {
    const follow = followUpFor(id) orelse return null;
    return follow.event_id;
}

/// Writes the body of event `id` (WifiEventNoArgs, StaConnected, StaDisconnected, or StaScanDone).
pub fn eventBody(w: *event.Writer, id: u32) Error!void {
    const default_state: State = .{};
    return eventBodyWithState(w, .{ .event_id = id }, &default_state);
}

pub fn eventBodyWithState(w: *event.Writer, follow: FollowUp, st: *const State) Error!void {
    if (follow.event_id == scan.Id.event_done) return scan.eventBody(w);
    if (follow.event_id == Id.event_no_args) return unsigned(w, 2, follow.no_args_code);
    const current_ssid = st.currentSsid();
    var buf: [64]u8 = undefined;
    var inner: event.Writer = .{ .buf = &buf };
    try inner.field(1, current_ssid);
    try unsigned(&inner, 2, @intCast(current_ssid.len));
    try inner.field(3, &bssid);
    if (follow.event_id == Id.event_disconnected) {
        try unsigned(&inner, 4, reason_assoc_leave);
    } else {
        try unsigned(&inner, 4, channel);
    }
    try w.field(2, inner.written());
}

/// Builds the serial frame carrying event `id` on endpoint RPCEvt.
pub fn eventFrame(out: *[frame.frame_size]u8, id: u32) Error!void {
    const default_state: State = .{};
    return eventFrameWithState(out, .{ .event_id = id }, &default_state);
}

pub fn eventFrameWithState(out: *[frame.frame_size]u8, follow: FollowUp, st: *const State) Error!void {
    var body_buf: [80]u8 = undefined;
    var b: event.Writer = .{ .buf = &body_buf };
    try eventBodyWithState(&b, follow, st);
    var proto_buf: [112]u8 = undefined;
    var proto: event.Writer = .{ .buf = &proto_buf };
    try event.rpc(&proto, .event, follow.event_id, b.written());
    var payload_buf: [144]u8 = undefined;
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

test "WifiSetConfig updates station SSID and WifiDisconnect/WifiStop emit events" {
    var link: Link = .{};
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    try frame.build(&sent, .{ .interface = .priv }, &caps);
    clock(&link, &sent, &got);
    frame.filler(&sent);
    clock(&link, &sent, &got);

    // Build Rpc_Req_WifiSetConfig with SSID "lab-net".
    var sta_buf: [32]u8 = undefined;
    var sta_w: event.Writer = .{ .buf = &sta_buf };
    try sta_w.field(1, "lab-net\x00");
    var cfg_buf: [48]u8 = undefined;
    var cfg_w: event.Writer = .{ .buf = &cfg_buf };
    try cfg_w.field(2, sta_w.written());
    var req_body_buf: [64]u8 = undefined;
    var req_body_w: event.Writer = .{ .buf = &req_body_buf };
    try req_body_w.field(2, cfg_w.written());
    var proto_buf: [96]u8 = undefined;
    var proto_w: event.Writer = .{ .buf = &proto_buf };
    try proto_w.key(1, 0);
    try proto_w.varint(@backingInt(event.Kind.request));
    try proto_w.key(2, 0);
    try proto_w.varint(Id.req_set_config);
    try proto_w.key(3, 0);
    try proto_w.varint(9);
    try proto_w.field(Id.req_set_config, req_body_w.written());
    var pay_buf: [128]u8 = undefined;
    var pay_w: event.Writer = .{ .buf = &pay_buf };
    try event.envelope(&pay_w, event.endpoint_response, proto_w.written());

    try frame.build(&sent, .{ .interface = .serial }, pay_w.written());
    clock(&link, &sent, &got);
    try std.testing.expectEqualStrings("lab-net", link.station_state.currentSsid());
    frame.filler(&sent);
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u64, Id.req_set_config + 256), try msgId(&got));

    // WifiDisconnect emits response + event_disconnected carrying "lab-net".
    var buf: [64]u8 = undefined;
    try frame.build(&sent, .{ .interface = .serial }, try request(&buf, Id.req_disconnect, 10));
    clock(&link, &sent, &got);
    frame.filler(&sent);
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u64, Id.req_disconnect + 256), try msgId(&got));
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u64, Id.event_disconnected), try msgId(&got));
    const disc_payload = (try frame.parse(&got)).payload;
    try std.testing.expect(std.mem.indexOf(u8, disc_payload, "lab-net") != null);

    // WifiStop emits response + event_no_args (WIFI_EVENT_STA_STOP).
    try frame.build(&sent, .{ .interface = .serial }, try request(&buf, Id.req_stop, 11));
    clock(&link, &sent, &got);
    frame.filler(&sent);
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u64, Id.req_stop + 256), try msgId(&got));
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u64, Id.event_no_args), try msgId(&got));
}
