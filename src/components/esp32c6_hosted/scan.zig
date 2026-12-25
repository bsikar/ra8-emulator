//! The C6 model's Wi-Fi scan: scripted access point records matching the
//! EK-RA8D2 bench capture (tests/fixtures/esp_hosted/scan.bin, RA8EMU-599).
//!
//! WifiScanStart is acknowledged and followed by Event_StaScanDone with
//! the scripted AP count and scan_id 128; WifiScanGetApNum answers the
//! count and WifiScanGetApRecords answers the bench AP record
//! ("ra8-c6-bench", 20:6e:f1:11:4b:4d, channel 6, -25 dBm, open).
//! Field numbers follow esp-hosted-mcu v2.12.12 esp_hosted_rpc.proto.
const event = @import("event.zig");
const std = @import("std");

pub const Error = event.Error;

pub const Id = struct {
    pub const req_start: u32 = 286;
    pub const req_ap_num: u32 = 288;
    pub const req_ap_records: u32 = 289;
    pub const event_done: u32 = 774;
};

/// One scripted access point returned by `Resp_WifiScanGetApRecords`.
/// Defaults match C6-B's Soft-AP record in `tests/fixtures/esp_hosted/scan.bin`.
pub const Ap = struct {
    bssid: [6]u8 = .{ 0x20, 0x6E, 0xF1, 0x11, 0x4B, 0x4D },
    ssid: []const u8 = "ra8-c6-bench",
    primary: u32 = 6,
    second: u32 = 1,
    rssi: i32 = -25,
    authmode: u32 = 0,
    bitmask: u32 = 7,
    country_cc: [3]u8 = .{ 0, 0, 0 },
    include_he_ap: bool = true,
    bandwidth: u32 = 2,
};

pub const default_aps = [_]Ap{.{}};
pub const found: u32 = default_aps.len;
/// First scan id emitted by ESP-IDF's `WIFI_EVENT_SCAN_DONE` on C6-A.
pub const scan_id: u32 = 128;

const wire_varint: u3 = 0;

fn unsigned(w: *event.Writer, number: u32, value: u32) Error!void {
    try w.key(number, wire_varint);
    try w.varint(value);
}

fn signed(w: *event.Writer, number: u32, value: i32) Error!void {
    try w.key(number, wire_varint);
    try w.varint(@bitCast(@as(i64, value)));
}

/// Writes `WifiApRecord` matching esp-hosted's wire encoding (including the
/// NUL-terminated SSID bytes and nested `WifiCountry` / `WifiHeApInfo`).
pub fn apRecord(w: *event.Writer, ap: Ap) Error!void {
    try w.field(1, &ap.bssid);
    var ssid_buf: [33]u8 = undefined;
    if (ap.ssid.len >= ssid_buf.len) return Error.NoRoom;
    @memcpy(ssid_buf[0..ap.ssid.len], ap.ssid);
    ssid_buf[ap.ssid.len] = 0;
    try w.field(2, ssid_buf[0 .. ap.ssid.len + 1]);
    if (ap.primary != 0) try unsigned(w, 3, ap.primary);
    if (ap.second != 0) try unsigned(w, 4, ap.second);
    if (ap.rssi != 0) try signed(w, 5, ap.rssi);
    if (ap.authmode != 0) try unsigned(w, 6, ap.authmode);
    if (ap.bitmask != 0) try unsigned(w, 10, ap.bitmask);
    var country_buf: [8]u8 = undefined;
    var country: event.Writer = .{ .buf = &country_buf };
    try country.field(1, &ap.country_cc);
    try w.field(11, country.written());
    if (ap.include_he_ap) try w.field(12, &.{});
    if (ap.bandwidth != 0) try unsigned(w, 13, ap.bandwidth);
}

/// Writes the response body for scan request `id` using `default_aps`;
/// false when `id` is not a scan request.
pub fn body(w: *event.Writer, id: u32) Error!bool {
    return bodyFor(w, id, &default_aps);
}

/// Writes the response body for scan request `id` against scripted `aps`.
pub fn bodyFor(w: *event.Writer, id: u32, aps: []const Ap) Error!bool {
    switch (id) {
        Id.req_start => {},
        Id.req_ap_num => if (aps.len != 0) try unsigned(w, 2, @intCast(aps.len)),
        Id.req_ap_records => try records(w, aps),
        else => return false,
    }
    return true;
}

fn records(w: *event.Writer, aps: []const Ap) Error!void {
    if (aps.len != 0) try unsigned(w, 2, @intCast(aps.len));
    for (aps) |ap| {
        var buf: [96]u8 = undefined;
        var record: event.Writer = .{ .buf = &buf };
        try apRecord(&record, ap);
        try w.field(3, record.written());
    }
}

/// Writes `Rpc_Event_StaScanDone` for the default bench scan.
pub fn eventBody(w: *event.Writer) Error!void {
    return eventBodyFor(w, found, scan_id);
}

/// Writes `Rpc_Event_StaScanDone`: status 0 (success), `count` results, `id`.
pub fn eventBodyFor(w: *event.Writer, count: u32, id: u32) Error!void {
    var buf: [16]u8 = undefined;
    var done: event.Writer = .{ .buf = &buf };
    if (count != 0) try unsigned(&done, 2, count);
    if (id != 0) try unsigned(&done, 3, id);
    try w.field(2, done.written());
}

test "esp32c6 scan apRecord encodes NUL-terminated SSID and rejects SSID over 32 bytes" {
    var buf: [128]u8 = undefined;
    var w: event.Writer = .{ .buf = &buf };
    try apRecord(&w, .{});
    const out = w.written();
    try std.testing.expect(out.len > 20);
    try std.testing.expect(std.mem.indexOf(u8, out, "ra8-c6-bench\x00") != null);

    var w2: event.Writer = .{ .buf = &buf };
    const long_ssid = "012345678901234567890123456789012"; // 33 bytes
    try std.testing.expectError(Error.NoRoom, apRecord(&w2, .{ .ssid = long_ssid }));
}

test "esp32c6 scan body, bodyFor, and eventBodyFor dispatch request ids" {
    var buf: [256]u8 = undefined;

    var w_start: event.Writer = .{ .buf = &buf };
    try std.testing.expect(try body(&w_start, Id.req_start));
    try std.testing.expectEqual(@as(usize, 0), w_start.written().len);

    var w_num: event.Writer = .{ .buf = &buf };
    try std.testing.expect(try body(&w_num, Id.req_ap_num));
    try std.testing.expect(w_num.written().len >= 2);

    var w_rec: event.Writer = .{ .buf = &buf };
    try std.testing.expect(try body(&w_rec, Id.req_ap_records));
    try std.testing.expect(std.mem.indexOf(u8, w_rec.written(), "ra8-c6-bench\x00") != null);

    var w_empty: event.Writer = .{ .buf = &buf };
    try std.testing.expect(try bodyFor(&w_empty, Id.req_ap_num, &.{}));
    try std.testing.expectEqual(@as(usize, 0), w_empty.written().len);

    var w_unknown: event.Writer = .{ .buf = &buf };
    try std.testing.expect(!try body(&w_unknown, 9999));

    var w_evt: event.Writer = .{ .buf = &buf };
    try eventBody(&w_evt);
    try std.testing.expect(w_evt.written().len >= 4);
}
