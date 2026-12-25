//! The body of a `usbip_traffic` boundary record: one thing the USB/IP host
//! did, as the bytes the bridge took off its socket. Replay feeds the same
//! bytes to the device with no socket.
//!
//! Layout, little-endian:
//!   u8  kind     1 import, 2 submit, 3 unlink, 4 disconnect,
//!                 5 progress (an URB's journal entry)
//!   u8  flags    bit 0: a disconnect that came after the poll's pump
//!   u16 head_len the command's header (the busid of an import)
//!   u32 data_len the OUT data a submit carries
//!   head, data
//!   u32 crc      CRC-32C over every byte above
//!
//! A reader that finds the CRC wrong or a length that does not fit the kind
//! refuses the record: replay feeding the device altered traffic would
//! diverge silently.
const std = @import("std");

const test_ra8_board = @import("ra8_board");
const test_record = @import("record.zig");
const traffic = @import("ra8_board").usb.traffic;

const Crc32c = std.hash.crc.@"CRC-32/ISCSI";

pub const Error = error{ Truncated, BadValue, BadCrc };

pub const Event = traffic.Event;

pub const Flags = struct {
    pub const pumped: u8 = 1;
};

const fixed_len: usize = 1 + 1 + 2 + 4;
const crc_len: usize = 4;

/// The record for `event`, appended to `writer`.
pub fn encode(writer: *std.Io.Writer, event: Event) !void {
    try check(event);
    var head: [fixed_len]u8 = undefined;
    head[0] = @backingInt(event.kind);
    head[1] = if (event.pumped) Flags.pumped else 0;
    std.mem.writeInt(u16, head[2..4], @intCast(event.head.len), .little);
    std.mem.writeInt(u32, head[4..8], @intCast(event.data.len), .little);
    var crc = Crc32c.init();
    crc.update(&head);
    crc.update(event.head);
    crc.update(event.data);
    try writer.writeAll(&head);
    try writer.writeAll(event.head);
    try writer.writeAll(event.data);
    try writer.writeInt(u32, crc.final(), .little);
}

/// Checks `body` and returns its event, borrowing the bytes from `body`.
pub fn decode(body: []const u8) Error!Event {
    if (body.len < fixed_len + crc_len) return Error.Truncated;
    const head_len = std.mem.readInt(u16, body[2..4], .little);
    const data_len = std.mem.readInt(u32, body[4..8], .little);
    const payload_len = body.len - fixed_len - crc_len;
    if (payload_len < head_len or payload_len - head_len != data_len) return Error.Truncated;
    const covered = body[0 .. body.len - crc_len];
    if (Crc32c.hash(covered) != std.mem.readInt(u32, body[body.len - crc_len ..][0..4], .little)) return Error.BadCrc;
    if (body[0] < @backingInt(traffic.Kind.import) or
        body[0] > @backingInt(traffic.Kind.progress)) return Error.BadValue;
    if (body[1] & ~Flags.pumped != 0) return Error.BadValue;
    const event: Event = .{
        .kind = @fromBackingInt(@intCast(body[0])),
        .pumped = body[1] & Flags.pumped != 0,
        .head = body[fixed_len..][0..head_len],
        .data = body[fixed_len + head_len ..][0..data_len],
    };
    check(event) catch return Error.BadValue;
    return event;
}

/// Whether `event` is shaped the way its kind is.
fn check(event: Event) error{BadValue}!void {
    if (event.pumped and event.kind != .disconnect) return error.BadValue;
    const ok = switch (event.kind) {
        .import => event.head.len >= 1 and event.head.len <= traffic.busid_max and event.data.len == 0,
        .submit => event.head.len == traffic.header_len and event.data.len <= traffic.max_data,
        .unlink => event.head.len == traffic.header_len and event.data.len == 0,
        .disconnect => event.head.len == 0 and event.data.len == 0,
        .progress => event.head.len == traffic.Progress.len and event.data.len == 0,
    };
    if (!ok) return error.BadValue;
}

const test_self = @This();

const codec = test_self;
const test_traffic = test_ra8_board.usb.traffic;
const test_record_2 = test_record;

fn encoded(buf: *std.Io.Writer.Allocating, event: codec.Event) ![]const u8 {
    buf.clearRetainingCapacity();
    try codec.encode(&buf.writer, event);
    return buf.written();
}

test "the traffic record is the next free boundary kind after the camera's" {
    try std.testing.expectEqual(@as(u16, 12), @backingInt(test_record_2.Boundary.What.usbip_traffic));
    const usbip_tag = @backingInt(test_record_2.Boundary.What.usbip_traffic);
    const cam_tag = @backingInt(test_record_2.Boundary.What.camera_frame);
    try std.testing.expect(usbip_tag > cam_tag);
}

test "import, submit, unlink and disconnect round-trip" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var header: [test_traffic.header_len]u8 = undefined;
    for (&header, 0..) |*b, i| {
        b.* = @truncate(i * 3);
    }
    const cases = [_]codec.Event{
        .{ .kind = .import, .head = "1-1" },
        .{ .kind = .submit, .head = &header, .data = "hello world" },
        .{ .kind = .submit, .head = &header },
        .{ .kind = .unlink, .head = &header },
        .{ .kind = .disconnect },
        .{ .kind = .disconnect, .pumped = true },
    };
    for (cases) |case| {
        const got = try codec.decode(try encoded(&buf, case));
        try std.testing.expectEqual(case.kind, got.kind);
        try std.testing.expectEqual(case.pumped, got.pumped);
        try std.testing.expectEqualSlices(u8, case.head, got.head);
        try std.testing.expectEqualSlices(u8, case.data, got.data);
    }
}

test "a record with a flipped bit, a short body or a lying length is refused" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var header = @as([test_traffic.header_len]u8, @splat(7));
    const body = try std.testing.allocator.dupe(
        u8,
        try encoded(&buf, .{ .kind = .submit, .head = &header, .data = "abcdef" }),
    );
    defer std.testing.allocator.free(body);
    for (0..body.len) |at| {
        body[at] ^= 0x10;
        defer body[at] ^= 0x10;
        try std.testing.expect(std.meta.isError(codec.decode(body)));
    }
    try std.testing.expectError(codec.Error.BadCrc, blk: {
        body[body.len - 1] ^= 1;
        defer body[body.len - 1] ^= 1;
        break :blk codec.decode(body);
    });
    for (0..body.len) |n| {
        try std.testing.expect(std.meta.isError(codec.decode(body[0..n])));
    }
}

test "a record that does not fit its kind is refused on both sides" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    const short = @as([8]u8, @splat(0));
    const header = @as([test_traffic.header_len]u8, @splat(0));
    const huge = try std.testing.allocator.alloc(u8, test_traffic.max_data + 1);
    defer std.testing.allocator.free(huge);
    const bad = [_]codec.Event{
        .{ .kind = .submit, .head = &short },
        .{ .kind = .submit, .head = &header, .data = huge },
        .{ .kind = .unlink, .head = &header, .data = "x" },
        .{ .kind = .import },
        .{ .kind = .disconnect, .head = "x" },
        .{ .kind = .submit, .head = &header, .pumped = true },
    };
    for (bad) |case| {
        try std.testing.expectError(error.BadValue, codec.encode(&buf.writer, case));
    }
    // The same shapes forged past the encoder still fail the decoder.
    var forged: [codec.fixed_len + 4]u8 = @splat(0);
    forged[0] = 9;
    std.mem.writeInt(u32, forged[8..12], std.hash.crc.@"CRC-32/ISCSI".hash(forged[0..8]), .little);
    try std.testing.expectError(codec.Error.BadValue, codec.decode(&forged));
}

test "a progress entry round-trips and one of the wrong size is refused" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    var head: [test_traffic.Progress.len]u8 = undefined;
    const progress: test_traffic.Progress = .{ .seqnum = 7, .moved = 64, .stage = 2, .done = false };
    progress.encode(&head);
    const got = try codec.decode(try encoded(&buf, .{ .kind = .progress, .head = &head }));
    try std.testing.expectEqual(progress, try test_traffic.Progress.decode(got.head));
    try std.testing.expectError(error.BadValue, encoded(&buf, .{ .kind = .progress, .head = head[0..4] }));
    try std.testing.expectError(error.BadValue, encoded(&buf, .{ .kind = .progress, .head = &head, .data = "x" }));
}
