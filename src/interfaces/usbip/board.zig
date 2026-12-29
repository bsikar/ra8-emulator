//! Which device the usbip bridge exports (RA8EMU-75 slice 3c): the board's
//! own USBFS device, the CDC ACM port the firmware presents on the FS jack.
//! Its descriptors are read off the scripted host that enumerates that jack
//! when no cable is in, so the bridge shows a host exactly what the
//! firmware answered and never a copy kept by hand.
const std = @import("std");

const wire = @import("wire.zig");

const exp = @import("exported.zig");
const usbfs = @import("ra8_chip").periph.usbfs;

/// Where the FS jack sits on the emulated bus: root port 1, full speed.
pub const fs_place = exp.Place{
    .path = "/sys/devices/ra8/usbfs",
    .busid = "1-1",
    .busnum = 1,
    .devnum = 2,
    .speed = .full,
};

/// Where the HS jack sits on the emulated bus: root port 2, high speed.
pub const hs_place = exp.Place{
    .path = "/sys/devices/ra8/usbhs",
    .busid = "1-2",
    .busnum = 1,
    .devnum = 3,
    .speed = .high,
};

/// The FS device as an export, once the scripted host has enumerated it.
/// Null until enumeration finishes; an error when what the firmware sent
/// is not a device and configuration descriptor at all.
pub fn fsExport(script: *const usbfs.host.Host) exp.Error!?exp.Export {
    if (!script.done()) return null;
    return try exp.fromDescriptors(fs_place, &script.device, script.configuration());
}

/// The HS device as an export, once its scripted host has enumerated it.
/// Null until enumeration finishes; exported on `1-2` at high speed.
pub fn hsExport(script: *const usbfs.host.Host) exp.Error!?exp.Export {
    if (!script.done()) return null;
    return try exp.fromDescriptors(hs_place, &script.device, script.configuration());
}

/// Build a USBHS export directly from raw device and configuration descriptors.
pub fn hsExportFromDescriptors(device_desc: []const u8, config_desc: []const u8) exp.Error!exp.Export {
    return try exp.fromDescriptors(hs_place, device_desc, config_desc);
}

/// A CDC ACM device: class 0xEF/2/1 (IAD), VID 0x045B PID 0x5310, bcd 1.00.
const device = [_]u8{ 18, 1, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 0x5B, 0x04, 0x10, 0x53, 0x00, 0x01, 1, 2, 3, 1 };

/// Configuration 1: an IAD, a CDC communication interface with one
/// functional descriptor and an interrupt endpoint, a data interface with
/// two bulk endpoints, and an alternate setting that must not be listed.
const config = [_]u8{
    9,  2,  75,   0,    2,    1, 0,    0x80, 50,
    8,  11, 0,    2,    2,    2, 1,    0,    9,
    4,  0,  0,    1,    2,    2, 1,    0,    5,
    36, 0,  0x10, 0x01, 7,    5, 0x83, 3,    16,
    0,  16, 9,    4,    1,    0, 2,    0x0A, 0,
    0,  0,  7,    5,    0x81, 2, 0,    2,    0,
    7,  5,  0x01, 2,    0,    2, 0,    9,    4,
    1,  1,  0,    0x0A, 0,    0, 0,
};

const board = exp.board;

/// A scripted host that has enumerated `device` and `config`.
fn enumerated() usbfs.host.Host {
    var script = usbfs.host.Host{};
    script.device = device;
    @memcpy(script.config[0..config.len], &config);
    script.config_len = config.len;
    script.step = .configured;
    return script;
}

test "nothing is exported before the FS jack has enumerated" {
    const script = usbfs.host.Host{};
    try std.testing.expectEqual(@as(?exp.Export, null), try board.fsExport(&script));
}

test "the enumerated FS device exports as 1-1 at full speed" {
    const script = enumerated();
    const item = (try board.fsExport(&script)).?;
    try std.testing.expectEqualStrings("1-1", item.device.busid);
    try std.testing.expectEqual(wire.Speed.full, item.device.speed);
    try std.testing.expectEqual(@as(u16, 0x045B), item.device.vendor);
    try std.testing.expectEqual(@as(u16, 0x5310), item.device.product);
    try std.testing.expectEqual(@as(u8, 2), item.count);
}

test "a device descriptor of the wrong type is refused" {
    var script = enumerated();
    script.device[1] = 2;
    try std.testing.expectError(error.BadDescriptor, board.fsExport(&script));
}

test "the enumerated HS device exports as 1-2 at high speed" {
    const empty = usbfs.host.Host{};
    try std.testing.expectEqual(@as(?exp.Export, null), try board.hsExport(&empty));
    const script = enumerated();
    const item = (try board.hsExport(&script)).?;
    try std.testing.expectEqualStrings("1-2", item.device.busid);
    try std.testing.expectEqualStrings("/sys/devices/ra8/usbhs", item.device.path);
    try std.testing.expectEqual(@as(u32, 3), item.device.devnum);
    try std.testing.expectEqual(wire.Speed.high, item.device.speed);
    try std.testing.expectEqual(@as(u16, 0x045B), item.device.vendor);
    try std.testing.expectEqual(@as(u16, 0x5310), item.device.product);
    const direct = try board.hsExportFromDescriptors(&device, &config);
    try std.testing.expectEqualStrings("1-2", direct.device.busid);
    try std.testing.expectEqual(wire.Speed.high, direct.device.speed);
}
