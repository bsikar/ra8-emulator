//! esp-hosted RPC requests from the host and the C6's answers to them.
//!
//! A request arrives on the serial interface as two TLVs, the endpoint
//! name and the protobuf `Rpc` message. The model reads the envelope
//! (msg_type 1, msg_id 2, uid 3) and answers the requests it knows with a
//! response on endpoint RPCRsp that echoes the uid. Field numbers follow
//! esp-hosted-mcu v2.12.12 common/proto/esp_hosted_rpc.proto; the
//! version reported is the co-processor firmware the bench runs, 2.12.11.
const std = @import("std");

const event = @import("event.zig");
const frame = @import("frame.zig");
const Link = @import("link.zig").Link;
const station = @import("station.zig");

pub const Error = error{ Truncated, NotRequest } || event.Error;

pub const Id = struct {
    const req_fw_version: u32 = 350;
    const req_base: u32 = 256;
    const resp_base: u32 = 512;

    /// The response id answering request `id`, or null when outside the request range.
    fn responseTo(id: u32) ?u32 {
        if (id < req_base) return null;
        return std.math.add(u32, id - req_base, resp_base) catch null;
    }
};

/// Station requests the model acknowledges with resp 0 and nothing else:
/// SetWifiMode, WifiInit, WifiDeinit, WifiStart, WifiStop, WifiConnect,
/// WifiDisconnect and WifiSetConfig, as in ra8-firmware's host-test model.
pub const bare = [_]u32{ 260, 278, 279, 280, 281, 282, 283, 284 };

/// True when the model answers `id` with a bare acknowledgement.
fn isBare(id: u32) bool {
    for (bare) |known| {
        if (known == id) return true;
    }
    return false;
}

/// The co-processor firmware version the bench C6 reports.
pub const Version = struct { major: u32 = 2, minor: u32 = 12, patch: u32 = 11 };
/// ESP_PRIV_FIRMWARE_CHIP_ESP32C6.
const chip_id: u32 = 0x0D;
const idf_target: []const u8 = "esp32c6";

pub const Request = struct { id: u32, uid: u32, payload: []const u8 = &.{} };

const wire_varint: u3 = 0;

/// Reads protobuf wire values from a byte slice.
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn done(self: *const Reader) bool {
        return self.pos >= self.buf.len;
    }

    pub fn varint(self: *Reader) Error!u64 {
        var value: u64 = 0;
        var shift: u32 = 0;
        while (shift < 64) : (shift += 7) {
            if (self.pos >= self.buf.len) return Error.Truncated;
            const b = self.buf[self.pos];
            self.pos += 1;
            if (shift == 63 and b > 1) return Error.Truncated;
            value |= @as(u64, b & 0x7F) << @as(u6, @intCast(shift));
            if (b < 0x80) return value;
        }
        return Error.Truncated;
    }

    pub fn bytes(self: *Reader) Error![]const u8 {
        const len = try self.varint();
        if (len > self.buf.len - self.pos) return Error.Truncated;
        const start = self.pos;
        self.pos += @intCast(len);
        return self.buf[start..self.pos];
    }

    /// Steps over the value of a field with wire type `wire`.
    pub fn skip(self: *Reader, wire: u3) Error!void {
        switch (wire) {
            0 => _ = try self.varint(),
            1 => try self.advance(8),
            2 => _ = try self.bytes(),
            5 => try self.advance(4),
            else => return Error.Truncated,
        }
    }

    fn advance(self: *Reader, count: usize) Error!void {
        if (count > self.buf.len - self.pos) return Error.Truncated;
        self.pos += count;
    }
};

/// The value of the data TLV in a serial payload, or null when absent.
pub fn tlvData(payload: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (payload.len - pos >= 3) {
        const tag = payload[pos];
        const len = @as(usize, payload[pos + 1]) | @as(usize, payload[pos + 2]) << 8;
        pos += 3;
        if (len > payload.len - pos) return null;
        if (tag == event.tag_data) return payload[pos .. pos + len];
        pos += len;
    }
    return null;
}

/// Reads the envelope of an `Rpc` request message.
pub fn request(proto: []const u8) Error!Request {
    var r: Reader = .{ .buf = proto };
    var values = [3]u64{ 0, 0, 0 };
    var payload: []const u8 = &.{};
    while (!r.done()) {
        const key = try r.varint();
        const number = key >> 3;
        const wire: u3 = @truncate(key);
        if (wire == wire_varint and number >= 1 and number <= 3) {
            values[@intCast(number - 1)] = try r.varint();
        } else if (wire == 2 and number >= Id.req_base) {
            payload = try r.bytes();
        } else try r.skip(wire);
    }
    if (values[0] != @backingInt(event.Kind.request)) return Error.NotRequest;
    return .{ .id = @truncate(values[1]), .uid = @truncate(values[2]), .payload = payload };
}

/// Writes an `Rpc` response envelope carrying `body` as payload `id`.
pub fn response(w: *event.Writer, id: u32, uid: u32, body: []const u8) Error!void {
    try w.key(1, wire_varint);
    try w.varint(@backingInt(event.Kind.response));
    try w.key(2, wire_varint);
    try w.varint(id);
    try w.key(3, wire_varint);
    try w.varint(uid);
    try w.field(id, body);
}

/// Writes `Rpc_Resp_GetCoprocessorFwVersion` with resp 0 (left default).
fn fwVersion(w: *event.Writer) Error!void {
    const version: Version = .{};
    try w.key(2, wire_varint);
    try w.varint(version.major);
    try w.key(3, wire_varint);
    try w.varint(version.minor);
    try w.key(4, wire_varint);
    try w.varint(version.patch);
    try w.key(8, wire_varint);
    try w.varint(chip_id);
    try w.field(9, idf_target);
}

/// Builds the frame answering `req`; false when the model has no answer.
pub fn answerFrame(out: *[frame.frame_size]u8, req: Request) Error!bool {
    const default_state: station.State = .{};
    return answerFrameWithState(out, req, &default_state);
}

pub fn answerFrameWithState(out: *[frame.frame_size]u8, req: Request, st: *const station.State) Error!bool {
    var body_buf: [256]u8 = undefined;
    var body: event.Writer = .{ .buf = &body_buf };
    if (req.id == Id.req_fw_version) {
        try fwVersion(&body);
    } else if (!isBare(req.id) and !try station.bodyWithState(&body, req.id, st)) return false;
    var proto_buf: [320]u8 = undefined;
    var proto: event.Writer = .{ .buf = &proto_buf };
    const resp_id = Id.responseTo(req.id) orelse return false;
    try response(&proto, resp_id, req.uid, body.written());
    var payload_buf: [384]u8 = undefined;
    var payload: event.Writer = .{ .buf = &payload_buf };
    try event.envelope(&payload, event.endpoint_response, proto.written());
    try frame.build(out, .{ .interface = .serial, .if_num = 0 }, payload.written());
    return true;
}

const caps = [_]u8{ 0x22, 15, 0x44, 1, 0, 0x45, 1, 0x0D, 0x46, 1, 0, 0x47, 1, 80, 0x48, 1, 60 };

/// Builds the host's Req_GetCoprocessorFwVersion as serial TLVs.
fn fwRequest(buf: []u8, kind: event.Kind, uid: u32) ![]const u8 {
    var proto_buf: [32]u8 = undefined;
    var proto: event.Writer = .{ .buf = &proto_buf };
    try proto.key(1, 0);
    try proto.varint(@backingInt(kind));
    try proto.key(2, 0);
    try proto.varint(Id.req_fw_version);
    try proto.key(3, 0);
    try proto.varint(uid);
    try proto.field(Id.req_fw_version, &.{});
    var payload: event.Writer = .{ .buf = buf };
    try event.envelope(&payload, event.endpoint_response, proto.written());
    return payload.written();
}

/// Reads every varint field of `body` into `out`, indexed by field number.
fn varints(body: []const u8, out: []u64) !void {
    var r: Reader = .{ .buf = body };
    while (!r.done()) {
        const key = try r.varint();
        const wire: u3 = @truncate(key);
        if (wire == 0 and key >> 3 < out.len) {
            out[@intCast(key >> 3)] = try r.varint();
        } else try r.skip(wire);
    }
}

fn clock(link: *Link, sent: *const [frame.frame_size]u8, got: *[frame.frame_size]u8) void {
    for (sent, got) |byte, *out| {
        out.* = link.exchange(byte);
    }
}

test "the reader decodes a multi-byte varint and a length-delimited field" {
    var r: Reader = .{ .buf = &.{ 0x81, 0x06, 0x03, 'a', 'b', 'c' } };
    try std.testing.expectEqual(@as(u64, 769), try r.varint());
    try std.testing.expectEqualSlices(u8, "abc", try r.bytes());
    try std.testing.expect(r.done());
    try std.testing.expectError(Error.Truncated, r.varint());
}

test "the data TLV is found after the endpoint TLV" {
    var buf: [64]u8 = undefined;
    const payload = try fwRequest(&buf, .request, 1);
    const proto = tlvData(payload) orelse return error.TestUnexpectedResult;
    const req = try request(proto);
    try std.testing.expectEqual(Id.req_fw_version, req.id);
    try std.testing.expectEqual(@as(u32, 1), req.uid);
    try std.testing.expectEqual(@as(?[]const u8, null), tlvData(&.{ 0x01, 9, 0 }));
}

test "a response or event is not taken as a request" {
    var buf: [64]u8 = undefined;
    const payload = try fwRequest(&buf, .response, 1);
    try std.testing.expectError(Error.NotRequest, request(tlvData(payload).?));
}

test "the firmware version answer echoes the uid and reports 2.12.11 on an ESP32-C6" {
    var out: [frame.frame_size]u8 = undefined;
    try std.testing.expect(try answerFrame(&out, .{ .id = Id.req_fw_version, .uid = 7 }));
    const got = try frame.parse(&out);
    try std.testing.expectEqual(frame.Interface.serial, got.header.interface);
    const proto = tlvData(got.payload).?;
    var envelope = @as([4]u64, @splat(0));
    try varints(proto, &envelope);
    try std.testing.expectEqual(@as(u64, 2), envelope[1]);
    try std.testing.expectEqual(@as(u64, 606), envelope[2]);
    try std.testing.expectEqual(@as(u64, 7), envelope[3]);
    try std.testing.expect(std.mem.indexOf(u8, got.payload, event.endpoint_response) != null);
    try std.testing.expect(std.mem.indexOf(u8, proto, idf_target) != null);
}

test "the firmware version body carries version, chip id and target" {
    var buf: [32]u8 = undefined;
    var w: event.Writer = .{ .buf = &buf };
    try fwVersion(&w);
    var fields = @as([9]u64, @splat(0));
    try varints(w.written(), &fields);
    try std.testing.expectEqual(@as(u64, 0), fields[1]);
    try std.testing.expectEqual(@as(u64, 2), fields[2]);
    try std.testing.expectEqual(@as(u64, 12), fields[3]);
    try std.testing.expectEqual(@as(u64, 11), fields[4]);
    try std.testing.expectEqual(@as(u64, 0x0D), fields[8]);
}

test "an unknown request gets no answer" {
    var out: [frame.frame_size]u8 = undefined;
    try std.testing.expect(!try answerFrame(&out, .{ .id = 999, .uid = 1 }));
}

test "the link answers the request only after the host announces itself" {
    var link: Link = .{};
    var sent: [frame.frame_size]u8 = undefined;
    var got: [frame.frame_size]u8 = undefined;
    var buf: [64]u8 = undefined;
    const req = try fwRequest(&buf, .request, 1);

    try frame.build(&sent, .{ .interface = .serial }, req);
    clock(&link, &sent, &got);
    try std.testing.expect(!link.dataReady());

    try frame.build(&sent, .{ .interface = .priv }, &caps);
    clock(&link, &sent, &got);
    try frame.build(&sent, .{ .interface = .serial }, req);
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u32, 1), link.boots_sent);
    try std.testing.expect(link.dataReady());

    frame.filler(&sent);
    clock(&link, &sent, &got);
    try std.testing.expectEqual(@as(u32, 1), link.replies_sent);
    try std.testing.expect(!link.dataReady());
    const proto = tlvData((try frame.parse(&got)).payload).?;
    var envelope = @as([4]u64, @splat(0));
    try varints(proto, &envelope);
    try std.testing.expectEqual(@as(u64, 606), envelope[2]);
    try std.testing.expectEqual(@as(u64, 1), envelope[3]);
}

test "station requests get a bare acknowledgement echoing the uid" {
    for (bare) |id| {
        var out: [frame.frame_size]u8 = undefined;
        try std.testing.expect(try answerFrame(&out, .{ .id = id, .uid = 5 }));
        const proto = tlvData((try frame.parse(&out)).payload).?;
        var envelope = @as([4]u64, @splat(0));
        try varints(proto, &envelope);
        try std.testing.expectEqual(@as(u64, 2), envelope[1]);
        try std.testing.expectEqual(@as(u64, id + 256), envelope[2]);
        try std.testing.expectEqual(@as(u64, 5), envelope[3]);
    }
    try std.testing.expectEqual(@as(u32, 536), Id.responseTo(280));
    try std.testing.expect(!isBare(Id.req_fw_version));
}
