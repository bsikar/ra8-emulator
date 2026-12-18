//! The esp-hosted frame: a 12-byte packed header followed by its payload.
//!
//! Every SPI transaction between the RA8 and the ESP32-C6 clocks one
//! 1600-byte frame each way. The header is esp-hosted-mcu's
//! `struct esp_payload_header`: byte 0 packs if_type (bits 3:0) and if_num
//! (bits 7:4), the 16-bit fields are little endian, and the checksum is a
//! wrapping 16-bit byte sum from the header through the payload with the
//! checksum field counted as zero. An idle filler is if_type = max_if,
//! if_num = 0xF and nothing else.
const std = @import("std");

const hosted = @import("hosted.zig");

pub const frame_size: u16 = 1600;
pub const header_size: u16 = 12;
pub const max_payload: u16 = frame_size - header_size;
pub const filler_if_num: u4 = 0xF;

/// esp-hosted-mcu's `ESP_*_IF` interface numbers, as the bench
/// co-processor build numbers them (slot zero unused, max_if = 8).
pub const Interface = enum(u4) {
    invalid = 0,
    sta = 1,
    ap = 2,
    serial = 3,
    hci = 4,
    priv = 5,
    test_if = 6,
    eth = 7,
    max_if = 8,
    _,
};

pub const Header = struct {
    interface: Interface = .max_if,
    if_num: u4 = 0,
    flags: u8 = 0,
    len: u16 = 0,
    offset: u16 = 0,
    checksum: u16 = 0,
    seq: u16 = 0,
    throttle: u2 = 0,
    pkt_type: u8 = 0,

    pub fn decode(bytes: *const [header_size]u8) Header {
        return .{
            .interface = @fromBackingInt(@intCast(@as(u4, @truncate(bytes[0])))),
            .if_num = @truncate(bytes[0] >> 4),
            .flags = bytes[1],
            .len = std.mem.readInt(u16, bytes[2..4], .little),
            .offset = std.mem.readInt(u16, bytes[4..6], .little),
            .checksum = std.mem.readInt(u16, bytes[6..8], .little),
            .seq = std.mem.readInt(u16, bytes[8..10], .little),
            .throttle = @truncate(bytes[10]),
            .pkt_type = bytes[11],
        };
    }

    pub fn encode(self: Header, out: *[header_size]u8) void {
        out[0] = @as(u8, @backingInt(self.interface)) | @as(u8, self.if_num) << 4;
        out[1] = self.flags;
        std.mem.writeInt(u16, out[2..4], self.len, .little);
        std.mem.writeInt(u16, out[4..6], self.offset, .little);
        std.mem.writeInt(u16, out[6..8], self.checksum, .little);
        std.mem.writeInt(u16, out[8..10], self.seq, .little);
        out[10] = self.throttle;
        out[11] = self.pkt_type;
    }

    pub fn isFiller(self: Header) bool {
        return self.interface == .max_if and self.if_num == filler_if_num and
            self.len == 0;
    }
};

/// Upstream `compute_checksum()` over `frame[0 .. offset + len]`, skipping
/// the two checksum bytes as if they were zero.
pub fn checksum(frame: []const u8) u16 {
    var sum: u16 = 0;
    for (frame, 0..) |byte, index| {
        if (index == 6 or index == 7) continue;
        sum +%= byte;
    }
    return sum;
}

pub const Error = error{ ShortFrame, BadOffset, BadLength, BadChecksum };

/// Check a received frame and return its header and payload.
pub fn parse(frame: []const u8) Error!struct { header: Header, payload: []const u8 } {
    if (frame.len < header_size) return Error.ShortFrame;
    const header = Header.decode(frame[0..header_size]);
    if (header.isFiller()) return .{ .header = header, .payload = frame[0..0] };
    if (header.offset < header_size) return Error.BadOffset;
    const end = @as(usize, header.offset) + header.len;
    if (end > frame.len or end > frame_size) return Error.BadLength;
    if (checksum(frame[0..end]) != header.checksum) return Error.BadChecksum;
    return .{ .header = header, .payload = frame[header.offset..end] };
}

/// Fill `out` with one frame carrying `payload`; the rest is zero.
pub fn build(out: *[frame_size]u8, header: Header, payload: []const u8) Error!void {
    if (payload.len > max_payload) return Error.BadLength;
    @memset(out, 0);
    var h = header;
    h.len = @intCast(payload.len);
    h.offset = header_size;
    h.checksum = 0;
    @memcpy(out[header_size..][0..payload.len], payload);
    h.encode(out[0..header_size]);
    h.checksum = checksum(out[0 .. header_size + payload.len]);
    h.encode(out[0..header_size]);
}

/// Fill `out` with the co-processor's idle filler frame.
pub fn filler(out: *[frame_size]u8) void {
    @memset(out, 0);
    const h: Header = .{ .interface = .max_if, .if_num = filler_if_num };
    h.encode(out[0..header_size]);
}

/// Stamp `seq` into a built non-filler frame and recompute its header checksum.
pub fn setSeq(raw: *[frame_size]u8, seq: u16) void {
    var h = Header.decode(raw[0..header_size]);
    if (h.isFiller()) return;
    const end = @as(usize, h.offset) + h.len;
    if (end > frame_size) return;
    h.seq = seq;
    h.checksum = 0;
    h.encode(raw[0..header_size]);
    h.checksum = checksum(raw[0..end]);
    h.encode(raw[0..header_size]);
}

test "filler frame matches the model's idle header" {
    try std.testing.expectEqual(hosted.idle_header, @as(u8, @backingInt(Interface.max_if)) | 0xF0);
}

test "filler frame is 0xF8 then zeros and parses as filler" {
    var buf: [frame_size]u8 = undefined;
    filler(&buf);
    try std.testing.expectEqual(@as(u8, 0xF8), buf[0]);
    for (buf[1..]) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    const got = try parse(&buf);
    try std.testing.expect(got.header.isFiller());
    try std.testing.expectEqual(@as(usize, 0), got.payload.len);
}

test "header round trips through encode and decode" {
    const h: Header = .{
        .interface = .serial,
        .if_num = 3,
        .flags = 0x81,
        .len = 0x1234,
        .offset = 12,
        .checksum = 0xBEEF,
        .seq = 0xA55A,
        .throttle = 2,
        .pkt_type = 0x22,
    };
    var bytes: [header_size]u8 = undefined;
    h.encode(&bytes);
    try std.testing.expectEqualSlices(u8, &.{
        0x33, 0x81, 0x34, 0x12, 0x0C, 0x00, 0xEF, 0xBE, 0x5A, 0xA5, 0x02, 0x22,
    }, &bytes);
    try std.testing.expectEqualDeep(h, Header.decode(&bytes));
}

test "checksum is a wrapping byte sum that skips the checksum field" {
    var bytes = @as([300]u8, @splat(0xFF));
    bytes[6] = 0x12;
    bytes[7] = 0x34;
    try std.testing.expectEqual(@as(u16, @truncate(298 * 0xFF)), checksum(&bytes));
}

test "built frame parses back to the same payload" {
    var buf: [frame_size]u8 = undefined;
    const payload = [_]u8{ 0x01, 0x02, 0x03, 0xFE };
    try build(&buf, .{ .interface = .priv, .pkt_type = 0x22 }, &payload);
    const got = try parse(&buf);
    try std.testing.expectEqual(Interface.priv, got.header.interface);
    try std.testing.expectEqual(@as(u16, 12), got.header.offset);
    try std.testing.expectEqualSlices(u8, &payload, got.payload);
    const sum: u16 = 0x05 + 0x04 + 0x0C + 0x22 + 0x01 + 0x02 + 0x03 + 0xFE;
    try std.testing.expectEqual(sum, got.header.checksum);
}

test "a corrupted payload byte fails the checksum" {
    var buf: [frame_size]u8 = undefined;
    try build(&buf, .{ .interface = .serial }, "abc");
    buf[13] ^= 1;
    try std.testing.expectError(Error.BadChecksum, parse(&buf));
}

test "parse rejects short frames, low offsets and overruns" {
    try std.testing.expectError(Error.ShortFrame, parse(&@as([4]u8, @splat(0))));
    var buf: [frame_size]u8 = undefined;
    try build(&buf, .{ .interface = .serial }, "abc");
    buf[4] = 2;
    try std.testing.expectError(Error.BadOffset, parse(&buf));
    buf[4] = 12;
    buf[3] = 0x07;
    try std.testing.expectError(Error.BadLength, parse(&buf));
}

test "build refuses a payload larger than one frame holds" {
    var buf: [frame_size]u8 = undefined;
    const big = @as([max_payload + 1]u8, @splat(0));
    try std.testing.expectError(Error.BadLength, build(&buf, .{}, &big));
}
