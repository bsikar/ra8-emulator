//! The steps `usbip list` and `usbip attach` take, over any Io reader and
//! writer (RA8EMU-75 slice 5b): list the exports, import one, then run URBs
//! on it. The end-to-end check drives these against `--usbip PORT`; the
//! tests drive them against the server's own replies.
const std = @import("std");

const client = @import("client.zig");
const exp = @import("exported.zig");
const wire = @import("wire.zig");

pub const Error = error{ Refused, Unexpected, Overflow };

/// Ask for the device list and return the first export, or null when there
/// is none. The returned busid points into `record`.
pub fn first(reader: *std.Io.Reader, writer: *std.Io.Writer, record: *[wire.device_len]u8) !?client.Listed {
    var request: [wire.op_header_len]u8 = undefined;
    client.devlist(&request);
    try writer.writeAll(&request);
    try writer.flush();
    try expectReply(reader, wire.op.rep_devlist);
    const count = try reader.takeInt(u32, .big);
    if (count == 0) return null;
    try readRecord(reader, record);
    var scratch: [wire.device_len]u8 = undefined;
    for (1..count) |_| {
        try readRecord(reader, &scratch);
    }
    return try client.Listed.decode(record);
}

/// Import `busid`; the stream carries URBs once this returns.
pub fn import(
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    busid: []const u8,
    record: *[wire.device_len]u8,
) !client.Listed {
    var request: [client.import_len]u8 = undefined;
    try client.importRequest(&request, busid);
    try writer.writeAll(&request);
    try writer.flush();
    try expectReply(reader, wire.op.rep_import);
    try reader.readSliceAll(record);
    return client.Listed.decode(record);
}

/// Send one URB with its OUT data and read its reply, IN data into `in_buf`.
pub fn transfer(
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    urb: client.Urb,
    out_data: []const u8,
    in_buf: []u8,
) !client.Returned {
    var header: [wire.basic_len]u8 = undefined;
    client.submit(&header, urb);
    try writer.writeAll(&header);
    if (urb.direction == .out) try writer.writeAll(out_data[0..urb.length]);
    try writer.flush();
    try reader.readSliceAll(&header);
    const back = try client.Returned.decode(&header);
    if (back.seqnum != urb.seqnum) return error.Unexpected;
    if (urb.direction == .in and back.actual > 0) {
        if (back.actual > in_buf.len) return error.Overflow;
        try reader.readSliceAll(in_buf[0..back.actual]);
    }
    return back;
}

fn expectReply(reader: *std.Io.Reader, code: u16) !void {
    var header: [wire.op_header_len]u8 = undefined;
    try reader.readSliceAll(&header);
    const reply = try wire.OpHeader.decode(&header);
    if (reply.code != code) return error.Unexpected;
    if (reply.status != 0) return error.Refused;
}

/// One device record plus the interface entries its last byte counts.
fn readRecord(reader: *std.Io.Reader, record: *[wire.device_len]u8) !void {
    try reader.readSliceAll(record);
    try reader.discardAll(@as(usize, record[wire.device_len - 1]) * wire.interface_len);
}

/// usb_printer_vendor's descriptors, as the scripted host read them.
const test_device = [_]u8{ 0x12, 1, 0, 2, 0, 0, 0, 0x40, 0x09, 0x12, 0x01, 0, 0, 1, 0, 0, 0, 1 };
const test_config = [_]u8{
    9, 2,    0x37, 0, 2,    1, 0, 0x80, 0x32, 9,    4, 0,    0, 2, 7,    1, 2,    0,
    7, 5,    0x01, 2, 0x40, 0, 0, 7,    5,    0x82, 2, 0x40, 0, 0, 9,    4, 1,    0,
    2, 0xFF, 0,    0, 0,    7, 5, 0x81, 2,    0x40, 0, 0,    7, 5, 0x02, 2, 0x40, 0,
    0,
};
/// Swallows what a step sends when the test only checks what it reads.
var discard: std.Io.Writer.Discarding = .init(&.{});
const place = exp.Place{ .path = "/sys/devices/ra8/usbfs", .busid = "1-1", .speed = .full };

test "first reads the test_device list the server writes and returns its export" {
    const items = [_]exp.Export{try exp.fromDescriptors(place, &test_device, &test_config)};
    var reply: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer reply.deinit();
    try exp.writeDevlist(&reply.writer, &items);
    var stream: std.Io.Reader = .fixed(reply.written());
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    var record: [wire.device_len]u8 = undefined;
    const listed = (try first(&stream, &sent.writer, &record)).?;
    try std.testing.expectEqualStrings("1-1", listed.busid);
    try std.testing.expectEqual(@as(u16, 0x1209), listed.vendor);
    try std.testing.expectEqual(@as(u16, 0x0001), listed.product);
    try std.testing.expectEqual(reply.written().len, stream.seek);
    var request: std.Io.Reader = .fixed(sent.written());
    const served = try exp.server.answer(&request, &discard.writer, &items);
    try std.testing.expect(served.? == .listed);
}

test "an empty list is null" {
    var reply: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer reply.deinit();
    try exp.writeDevlist(&reply.writer, &.{});
    var stream: std.Io.Reader = .fixed(reply.written());
    var record: [wire.device_len]u8 = undefined;
    try std.testing.expectEqual(null, try first(&stream, &discard.writer, &record));
}

test "import sends the busid the server finds and reads its record" {
    const items = [_]exp.Export{try exp.fromDescriptors(place, &test_device, &test_config)};
    var reply: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer reply.deinit();
    try exp.writeImport(&reply.writer, &items[0]);
    var stream: std.Io.Reader = .fixed(reply.written());
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    var record: [wire.device_len]u8 = undefined;
    const listed = try import(&stream, &sent.writer, "1-1", &record);
    try std.testing.expectEqual(@as(u16, 0x1209), listed.vendor);
    var request: std.Io.Reader = .fixed(sent.written());
    const served = try exp.server.answer(&request, &discard.writer, &items);
    try std.testing.expectEqual(&items[0], served.?.imported);
}

test "a refused import is an error" {
    var reply: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer reply.deinit();
    try exp.writeImport(&reply.writer, null);
    var stream: std.Io.Reader = .fixed(reply.written());
    var record: [wire.device_len]u8 = undefined;
    try std.testing.expectError(error.Refused, import(&stream, &discard.writer, "9-9", &record));
}

test "an IN transfer reads the data its reply counts" {
    var reply: [wire.basic_len + test_device.len]u8 = undefined;
    wire.retSubmit(reply[0..wire.basic_len], 3, 0, test_device.len);
    @memcpy(reply[wire.basic_len..], &test_device);
    var stream: std.Io.Reader = .fixed(&reply);
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    var in_buf: [64]u8 = undefined;
    const urb = wire.client.Urb{
        .seqnum = 3,
        .devid = 0x10002,
        .direction = .in,
        .ep = 0,
        .length = 18,
        .setup = wire.client.getDescriptor(1, 0, 18),
    };
    const back = try transfer(&stream, &sent.writer, urb, &.{}, &in_buf);
    try std.testing.expectEqual(@as(u32, 18), back.actual);
    try std.testing.expectEqualSlices(u8, &test_device, in_buf[0..18]);
    try std.testing.expectEqual(wire.basic_len, sent.written().len);
    try std.testing.expectEqual(@as(u32, 3), (try wire.Submit.decode(sent.written())).seqnum);
}

test "an OUT transfer sends its data after the header and reads no data back" {
    var reply: [wire.basic_len]u8 = undefined;
    wire.retSubmit(&reply, 4, 0, 4);
    var stream: std.Io.Reader = .fixed(&reply);
    var sent: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sent.deinit();
    const urb = wire.client.Urb{ .seqnum = 4, .devid = 0x10002, .direction = .out, .ep = 2, .length = 4 };
    _ = try transfer(&stream, &sent.writer, urb, "ping", &.{});
    try std.testing.expectEqualStrings("ping", sent.written()[wire.basic_len..]);
}

test "a reply for another URB or with too much data is refused" {
    var reply: [wire.basic_len]u8 = undefined;
    wire.retSubmit(&reply, 9, 0, 0);
    var stream: std.Io.Reader = .fixed(&reply);
    const urb = wire.client.Urb{ .seqnum = 5, .devid = 1, .direction = .in, .ep = 1, .length = 8 };
    try std.testing.expectError(error.Unexpected, transfer(&stream, &discard.writer, urb, &.{}, &.{}));
    wire.retSubmit(&reply, 5, 0, 8);
    stream.seek = 0;
    var small: [4]u8 = undefined;
    try std.testing.expectError(error.Overflow, transfer(&stream, &discard.writer, urb, &.{}, &small));
}
