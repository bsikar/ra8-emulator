//! The event log's frame on the wire: [u32 len][u16 kind][u32 crc32c][payload].
//!
//! The frozen rules a reader may assume forever:
//!
//! - `len` counts the payload's bytes only, little-endian, and may not
//!   exceed `max_len`.
//! - `kind` is little-endian; which kinds exist is `record.zig`'s table,
//!   and a reader that does not know a kind skips it unless the table
//!   calls the kind mandatory.
//! - The CRC is CRC-32C (Castagnoli) over the two little-endian kind bytes
//!   followed by the whole payload.
//!
//! A reader that cannot make sense of a frame knows which of three things
//! happened: the bytes end inside a frame (a torn tail; recovery rewinds
//! to the last whole frame), a whole frame lies about its length or fails
//! its CRC (hard error), or the frame is whole and sound (deliver it).
const std = @import("std");

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const header_len: usize = 10;
/// The largest payload one frame may carry: the 16 MiB the async host
/// traffic queue caps at. A record that cannot bound itself is a bug, not
/// a growing number.
pub const max_len: usize = 16 * 1024 * 1024;

pub const Error = error{ Truncated, BadLength, BadCrc };

/// One decoded frame. `payload` borrows the bytes it was read from.
pub const Frame = struct {
    kind: u16,
    payload: []const u8,
};

/// The bytes one frame will occupy, for a writer that reserves first.
pub fn sizeOf(payload: []const u8) Error!usize {
    if (payload.len > max_len) return Error.BadLength;
    return header_len + payload.len;
}

/// Appends one frame to `writer`.
pub fn encode(writer: anytype, kind: u16, payload: []const u8) (Error || std.Io.Writer.Error)!void {
    if (payload.len > max_len) return Error.BadLength;
    var kind_bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &kind_bytes, kind, .little);
    var crc = Crc32c.init();
    crc.update(&kind_bytes);
    crc.update(payload);
    try writer.writeInt(u32, @intCast(payload.len), .little);
    try writer.writeAll(&kind_bytes);
    try writer.writeInt(u32, crc.final(), .little);
    try writer.writeAll(payload);
}

/// The CRC one frame at `kind` and `payload` carries, for a hand-encoded
/// test vector to check against.
pub fn crcOf(kind: u16, payload: []const u8) u32 {
    var kind_bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &kind_bytes, kind, .little);
    var crc = Crc32c.init();
    crc.update(&kind_bytes);
    crc.update(payload);
    return crc.final();
}

/// Decodes the frame that starts `bytes`, answering the frame (borrowing
/// the bytes) and how many bytes it consumed. Bytes that end inside the
/// header or inside the payload are a torn tail (`Truncated`); a whole
/// frame beyond the length bound or under a wrong CRC is hard.
pub fn decode(bytes: []const u8) Error!struct { frame: Frame, consumed: usize } {
    if (bytes.len < header_len) return Error.Truncated;
    const len = std.mem.readInt(u32, bytes[0..4], .little);
    if (len > max_len) return Error.BadLength;
    const kind = std.mem.readInt(u16, bytes[4..6], .little);
    const end = header_len + @as(usize, len);
    if (bytes.len < end) return Error.Truncated;
    const crc = std.mem.readInt(u32, bytes[6..10], .little);
    const payload = bytes[header_len..end];
    if (crcOf(kind, payload) != crc) return Error.BadCrc;
    return .{ .frame = .{ .kind = kind, .payload = payload }, .consumed = end };
}

const test_self = @This();

const format = test_self;

const test_kind: u16 = 0x0102;
const test_payload = [_]u8{ 0xDE, 0xAD };

fn appended(buf: *std.Io.Writer.Allocating, frame_kind: u16, frame_payload: []const u8) ![]u8 {
    try format.encode(&buf.writer, frame_kind, frame_payload);
    return buf.written();
}

test "the bytes are the frozen layout, and a hand-encoded frame decodes" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    _ = try appended(&buf, test_kind, &test_payload);
    var expected: [10 + test_payload.len]u8 = undefined;
    std.mem.writeInt(u32, expected[0..4], test_payload.len, .little);
    std.mem.writeInt(u16, expected[4..6], test_kind, .little);
    std.mem.writeInt(u32, expected[6..10], format.crcOf(test_kind, &test_payload), .little);
    @memcpy(expected[10..], &test_payload);
    try std.testing.expectEqualSlices(u8, &expected, buf.written());

    const decoded = try format.decode(&expected);
    try std.testing.expectEqual(test_kind, decoded.frame.kind);
    try std.testing.expectEqualSlices(u8, &test_payload, decoded.frame.payload);
    try std.testing.expectEqual(expected.len, decoded.consumed);
}

test "a two-frame log survives every truncation with either whole frames or a torn tail" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    _ = try appended(&buf, 1, &test_payload);
    _ = try appended(&buf, 2, "hello");
    const bytes = buf.written();
    const first_end = format.header_len + test_payload.len;
    for (0..bytes.len + 1) |cut| {
        var cursor: usize = 0;
        var kinds: usize = 0;
        while (cursor < cut) {
            const hit = format.decode(bytes[cursor..cut]) catch |err| {
                // A torn tail is the only way the scan stops early; a hard
                // error here would mean a whole frame failed to decode.
                try std.testing.expectEqual(error.Truncated, err);
                break;
            };
            try std.testing.expectEqual(@as(u16, @intCast(kinds + 1)), hit.frame.kind);
            kinds += 1;
            cursor += hit.consumed;
        }
        try std.testing.expectEqual(kinds, if (cut >= first_end) @as(usize, 1) + @intFromBool(cut == bytes.len) else 0);
    }
}

test "every single-bit flip inside a whole frame is refused" {
    var frame: [format.header_len + test_payload.len]u8 = undefined;
    std.mem.writeInt(u32, frame[0..4], test_payload.len, .little);
    std.mem.writeInt(u16, frame[4..6], test_kind, .little);
    std.mem.writeInt(u32, frame[6..10], format.crcOf(test_kind, &test_payload), .little);
    @memcpy(frame[format.header_len..], &test_payload);
    for (0..frame.len) |at| for (0..8) |bit| {
        var broken = frame;
        broken[at] ^= @as(u8, 1) << @intCast(bit);
        if (format.decode(&broken)) |_| {
            return error.BitFlipAccepted;
        } else |err| switch (err) {
            error.Truncated, error.BadLength, error.BadCrc => {},
        }
    };
}

test "a length beyond the bound is refused before any payload is read" {
    var header: [10]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], format.max_len + 1, .little);
    std.mem.writeInt(u16, header[4..6], test_kind, .little);
    std.mem.writeInt(u32, header[6..10], format.crcOf(test_kind, ""), .little);
    try std.testing.expectError(error.BadLength, format.decode(&header));
    // A frame that claims the largest legal payload but stops short is a
    // torn tail, not a corruption.
    std.mem.writeInt(u32, header[0..4], format.max_len, .little);
    try std.testing.expectError(error.Truncated, format.decode(&header));
}
