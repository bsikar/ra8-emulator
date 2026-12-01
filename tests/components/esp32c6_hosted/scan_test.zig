//! Tests for src/components/esp32c6_hosted/scan.zig and byte-for-byte replay
//! against the EK-RA8D2 bench capture (tests/fixtures/esp_hosted/scan.bin).
const std = @import("std");
const ra8 = @import("ra8");

const hosted = ra8.components.esp_hosted;
const event = hosted.event;
const frame = hosted.frame;
const scan = hosted.scan;
const station = hosted.station;
const Link = hosted.link.Link;

const scan_capture = @embedFile("../../fixtures/esp_hosted/scan.bin");
const txn_size: usize = 2 * @as(usize, frame.frame_size);

/// Bench C6-B `WifiApRecord` bytes from `scan.bin` (txn 72 RX).
const bench_ap_record = [_]u8{
    0x0A, 0x06, 0x20, 0x6E, 0xF1, 0x11, 0x4B, 0x4D,
    0x12, 0x0D, 'r',  'a',  '8',  '-',  'c',  '6',
    '-',  'b',  'e',  'n',  'c',  'h',  0x00, 0x18,
    0x06, 0x20, 0x01, 0x28, 0xE7, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, 0x50, 0x07,
    0x5A, 0x05, 0x0A, 0x03, 0x00, 0x00, 0x00, 0x62,
    0x00, 0x68, 0x02,
};

fn bodyOf(id: u32, buf: []u8) ![]const u8 {
    var w: event.Writer = .{ .buf = buf };
    try std.testing.expect(try station.body(&w, id));
    return w.written();
}

fn clock(link: *Link, sent: *const [frame.frame_size]u8, got: *[frame.frame_size]u8) void {
    for (sent, got) |byte, *out| out.* = link.exchange(byte);
}

test "ScanStart is acknowledged with an empty body" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try bodyOf(scan.Id.req_start, &buf)).len);
}

test "ScanStart is followed by the scan-done event" {
    try std.testing.expectEqual(scan.Id.event_done, station.followUp(scan.Id.req_start).?);
}

test "ScanGetApNum answers one access point" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x10, 1 }, try bodyOf(scan.Id.req_ap_num, &buf));
}

test "ScanGetApRecords answers the bench AP record" {
    var buf: [128]u8 = undefined;
    const want = [_]u8{ 0x10, 1, 0x1A, bench_ap_record.len } ++ bench_ap_record;
    try std.testing.expectEqualSlices(u8, &want, try bodyOf(scan.Id.req_ap_records, &buf));
}

test "StaScanDone reports success with one result and scan_id 128" {
    var buf: [16]u8 = undefined;
    var w: event.Writer = .{ .buf = &buf };
    try station.eventBody(&w, scan.Id.event_done);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x12, 5, 0x10, 1, 0x18, 0x80, 0x01 }, w.written());
}

test "each scan request gets a response frame and the event a frame" {
    var out: [frame.frame_size]u8 = undefined;
    for ([_]u32{ scan.Id.req_start, scan.Id.req_ap_num, scan.Id.req_ap_records }) |id| {
        try std.testing.expect(try hosted.rpc.answerFrame(&out, .{ .id = id, .uid = 7 }));
        try std.testing.expectEqual(frame.Interface.serial, (try frame.parse(&out)).header.interface);
    }
    try station.eventFrame(&out, scan.Id.event_done);
    try std.testing.expectEqual(frame.Interface.serial, (try frame.parse(&out)).header.interface);
}

test "bench capture scan.bin replays byte for byte through the C6 link model" {
    try std.testing.expectEqual(@as(usize, 73 * txn_size), scan_capture.len);
    const tx_indices = [_]usize{ 0, 67, 70 };
    const rx_indices = [_]usize{ 2, 11, 69, 72 };
    // The capture begins after 10 co-processor frames (boot + init + mac).
    var link: Link = .{ .caps_seen = true, .tx_seq = 10 };
    var filler: [frame.frame_size]u8 = undefined;
    frame.filler(&filler);
    var got: [frame.frame_size]u8 = undefined;
    var rx_seen: usize = 0;

    for (tx_indices) |tx_idx| {
        const tx_start = tx_idx * txn_size;
        const tx_frame: *const [frame.frame_size]u8 = scan_capture[tx_start..][0..frame.frame_size];
        clock(&link, tx_frame, &got);
        while (link.dataReady()) {
            clock(&link, &filler, &got);
            try std.testing.expect(rx_seen < rx_indices.len);
            const rx_start = rx_indices[rx_seen] * txn_size + frame.frame_size;
            const want = scan_capture[rx_start..][0..frame.frame_size];
            try std.testing.expectEqualSlices(u8, want, &got);
            rx_seen += 1;
        }
    }
    try std.testing.expectEqual(rx_indices.len, rx_seen);
}
