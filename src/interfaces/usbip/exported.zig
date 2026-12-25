//! What the USB/IP bridge tells a host about the device it exports
//! (RA8EMU-75): the device record and interface list built from the
//! descriptors the firmware itself serves, and the OP_REP_DEVLIST and
//! OP_REP_IMPORT replies that carry them.
//!
//! The descriptors are the bytes the firmware answered GET_DESCRIPTOR with,
//! so a host sees the same vendor, product and class it would on silicon.
/// The board device the bridge exports.
pub const board = @import("board.zig");

/// Endpoint 0 control URBs through the DCP.
pub const control = @import("control.zig");

/// The loopback socket that runs `server` for usbip hosts.
pub const listen = @import("listen.zig");

/// `--usbip PORT`: the live bridge on the board's USB tick.
pub const run = @import("run.zig");

/// The operation phase built on these exports.
const std = @import("std");

pub const server = @import("server.zig");

/// Bulk URBs on the FS device's pipes.
pub const urb = @import("urb.zig");

/// The imported connection's SUBMIT/UNLINK traffic.
pub const session = @import("session.zig");
const wire = @import("wire.zig");

/// The host taken away: recorded commands fed back with replies muted.
pub const replay = @import("replay.zig");

/// The live bridge a run polls at each board boundary.
pub const bridge = @import("bridge.zig");

/// A composite CDC device has two interfaces; room for a few more.
const max_interfaces: usize = 8;

const device_descriptor_len: usize = 18;
const type_device: u8 = 1;
const type_config: u8 = 2;
const type_interface: u8 = 4;

pub const Error = error{ BadDescriptor, TooManyInterfaces } || wire.Error;

/// One device as the bridge offers it.
pub const Export = struct {
    device: wire.Device,
    interfaces: [max_interfaces]wire.Interface = undefined,
    count: u8 = 0,

    pub fn list(self: *const Export) []const wire.Interface {
        return self.interfaces[0..self.count];
    }
};

/// Where and how fast the exported device sits on the virtual bus.
pub const Place = struct {
    path: []const u8,
    busid: []const u8,
    busnum: u32 = 1,
    devnum: u32 = 2,
    speed: wire.Speed,
};

/// Builds the export from a device descriptor and a full configuration
/// descriptor (the 9-byte header and everything wTotalLength covers).
pub fn fromDescriptors(place: Place, device: []const u8, config: []const u8) Error!Export {
    if (device.len < device_descriptor_len or device[1] != type_device) return error.BadDescriptor;
    if (config.len < 9 or config[0] < 9 or config[1] != type_config) return error.BadDescriptor;
    const total_len: usize = std.mem.readInt(u16, config[2..4], .little);
    if (total_len < config[0]) return error.BadDescriptor;
    var out = Export{ .device = .{
        .path = place.path,
        .busid = place.busid,
        .busnum = place.busnum,
        .devnum = place.devnum,
        .speed = place.speed,
        .vendor = std.mem.readInt(u16, device[8..10], .little),
        .product = std.mem.readInt(u16, device[10..12], .little),
        .bcd_device = std.mem.readInt(u16, device[12..14], .little),
        .class = device[4],
        .subclass = device[5],
        .protocol = device[6],
        .configuration_value = config[5],
        .configurations = device[17],
        .interfaces = config[4],
    } };
    try collect(&out, config[0..@min(total_len, config.len)]);
    return out;
}

/// Adds each interface's alternate setting 0, in descriptor order.
fn collect(out: *Export, config: []const u8) Error!void {
    var at: usize = 0;
    while (at + 2 <= config.len) {
        const len = config[at];
        if (len < 2 or at + len > config.len) return error.BadDescriptor;
        const entry = config[at .. at + len];
        if (entry[1] == type_interface and len >= 9 and entry[3] == 0) {
            if (out.count == max_interfaces) return error.TooManyInterfaces;
            out.interfaces[out.count] = .{ .class = entry[5], .subclass = entry[6], .protocol = entry[7] };
            out.count += 1;
        }
        at += len;
    }
    if (at != config.len) return error.BadDescriptor;
}

/// OP_REP_DEVLIST: the header, the device count, then each device record
/// followed by its interface entries.
pub fn writeDevlist(writer: anytype, exports: []const Export) !void {
    var header: [wire.op_header_len]u8 = undefined;
    (wire.OpHeader{ .code = wire.op.rep_devlist }).encode(&header);
    try writer.writeAll(&header);
    try writer.writeInt(u32, @intCast(exports.len), .big);
    for (exports) |*item| {
        var record: [wire.device_len]u8 = undefined;
        try item.device.encode(&record);
        try writer.writeAll(&record);
        for (item.list()) |entry| {
            var bytes: [wire.interface_len]u8 = undefined;
            entry.encode(&bytes);
            try writer.writeAll(&bytes);
        }
    }
}

/// The export an OP_REQ_IMPORT body asks for, if the bridge has it.
pub fn find(exports: []const Export, body: []const u8) wire.Error!?*const Export {
    const busid = try wire.importBusid(body);
    for (exports) |*item| {
        if (std.mem.eql(u8, item.device.busid, busid)) return item;
    }
    return null;
}

/// OP_REP_IMPORT: status 0 and the device record, or status 1 alone when
/// the busid names nothing exported.
pub fn writeImport(writer: anytype, found: ?*const Export) !void {
    var header: [wire.op_header_len]u8 = undefined;
    (wire.OpHeader{ .code = wire.op.rep_import, .status = if (found == null) 1 else 0 }).encode(&header);
    try writer.writeAll(&header);
    const item = found orelse return;
    var record: [wire.device_len]u8 = undefined;
    try item.device.encode(&record);
    try writer.writeAll(&record);
}

/// A CDC ACM device: class 0xEF/2/1 (IAD), VID 0x045B PID 0x5310, bcd 1.00.
const test_device = [_]u8{ 18, 1, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 0x5B, 0x04, 0x10, 0x53, 0x00, 0x01, 1, 2, 3, 1 };

/// Configuration 1: an IAD, a CDC communication interface with one
/// functional descriptor and an interrupt endpoint, a data interface with
/// two bulk endpoints, and an alternate setting that must not be listed.
const test_config = [_]u8{
    9,  2,  75,   0,    2,    1, 0,    0x80, 50,
    8,  11, 0,    2,    2,    2, 1,    0,    9,
    4,  0,  0,    1,    2,    2, 1,    0,    5,
    36, 0,  0x10, 0x01, 7,    5, 0x83, 3,    16,
    0,  16, 9,    4,    1,    0, 2,    0x0A, 0,
    0,  0,  7,    5,    0x81, 2, 0,    2,    0,
    7,  5,  0x01, 2,    0,    2, 0,    9,    4,
    1,  1,  0,    0x0A, 0,    0, 0,
};

const test_place = Place{ .path = "/sys/devices/ra8/usbhs", .busid = "1-1", .speed = .high };

test "the export takes its ids and class from the test_device descriptor" {
    const item = try fromDescriptors(test_place, &test_device, &test_config);
    try std.testing.expectEqual(@as(u16, 0x045B), item.device.vendor);
    try std.testing.expectEqual(@as(u16, 0x5310), item.device.product);
    try std.testing.expectEqual(@as(u16, 0x0100), item.device.bcd_device);
    try std.testing.expectEqual(@as(u8, 0xEF), item.device.class);
    try std.testing.expectEqual(@as(u8, 2), item.device.subclass);
    try std.testing.expectEqual(@as(u8, 1), item.device.protocol);
    try std.testing.expectEqual(@as(u8, 1), item.device.configurations);
    try std.testing.expectEqual(@as(u8, 1), item.device.configuration_value);
    try std.testing.expectEqual(@as(u8, 2), item.device.interfaces);
    try std.testing.expectEqual(wire.Speed.high, item.device.speed);
}

test "each interface's first alternate setting is listed in order" {
    const item = try fromDescriptors(test_place, &test_device, &test_config);
    const list = item.list();
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(u8, 2), list[0].class);
    try std.testing.expectEqual(@as(u8, 2), list[0].subclass);
    try std.testing.expectEqual(@as(u8, 1), list[0].protocol);
    try std.testing.expectEqual(@as(u8, 0x0A), list[1].class);
}

test "a short or mistyped descriptor is refused" {
    try std.testing.expectError(error.BadDescriptor, fromDescriptors(test_place, test_device[0..8], &test_config));
    try std.testing.expectError(error.BadDescriptor, fromDescriptors(test_place, &test_device, test_device[0..9]));
    var broken = test_config;
    broken[9] = 0;
    try std.testing.expectError(error.BadDescriptor, fromDescriptors(test_place, &test_device, &broken));
    var bad_total = test_config;
    std.mem.writeInt(u16, bad_total[2..4], 4, .little);
    try std.testing.expectError(error.BadDescriptor, fromDescriptors(test_place, &test_device, &bad_total));
    var bad_hdr = test_config;
    bad_hdr[0] = 5;
    try std.testing.expectError(error.BadDescriptor, fromDescriptors(test_place, &test_device, &bad_hdr));
    var trailing: [test_config.len + 1]u8 = undefined;
    @memcpy(trailing[0..test_config.len], &test_config);
    trailing[test_config.len] = 0xAA;
    std.mem.writeInt(u16, trailing[2..4], trailing.len, .little);
    try std.testing.expectError(error.BadDescriptor, fromDescriptors(test_place, &test_device, &trailing));
}

test "the test_device list carries the count, the record and its interfaces" {
    const items = [_]Export{try fromDescriptors(test_place, &test_device, &test_config)};
    var buf: [512]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try writeDevlist(&stream, &items);
    const out = stream.buffered();
    try std.testing.expectEqual(wire.op_header_len + 4 + wire.device_len + 2 * wire.interface_len, out.len);
    const header = try wire.OpHeader.decode(out);
    try std.testing.expectEqual(wire.op.rep_devlist, header.code);
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, out[8..12], .big));
    try std.testing.expectEqualStrings("1-1", out[12 + 256 .. 12 + 259]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 2, 1, 0, 0x0A, 0, 0, 0 }, out[12 + wire.device_len ..]);
}

test "an empty test_device list is the header and a zero count" {
    var buf: [16]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try writeDevlist(&stream, &.{});
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x11, 0x00, 0x05, 0, 0, 0, 0, 0, 0, 0, 0 }, stream.buffered());
}

test "an import of an exported busid answers status 0 and the record" {
    const items = [_]Export{try fromDescriptors(test_place, &test_device, &test_config)};
    var body = @as([wire.busid_len]u8, @splat(0));
    @memcpy(body[0..3], "1-1");
    const found = try find(&items, &body);
    try std.testing.expect(found != null);
    var buf: [wire.op_header_len + wire.device_len]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try writeImport(&stream, found);
    const header = try wire.OpHeader.decode(&buf);
    try std.testing.expectEqual(wire.op.rep_import, header.code);
    try std.testing.expectEqual(@as(u32, 0), header.status);
    try std.testing.expectEqual(buf.len, stream.buffered().len);
}

test "an import of an unknown busid answers status 1 with no record" {
    const items = [_]Export{try fromDescriptors(test_place, &test_device, &test_config)};
    var body = @as([wire.busid_len]u8, @splat(0));
    @memcpy(body[0..3], "2-1");
    const found = try find(&items, &body);
    try std.testing.expect(found == null);
    var buf: [64]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try writeImport(&stream, found);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0x11, 0x00, 0x03, 0, 0, 0, 1 }, stream.buffered());
}
