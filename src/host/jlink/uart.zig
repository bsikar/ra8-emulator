//! The serial console of an onboard J-Link, found from the probe's USB serial.
//! Port numbers are host-assigned and change across replugs and probe
//! firmware updates, so they are looked up at use time and never stored.
const builtin = @import("builtin");
const std = @import("std");

const linux = @import("uart/linux.zig");
const macos = @import("uart/macos.zig");
const windows = @import("uart/windows.zig");

/// The port for `serial` (`COM13`, `/dev/serial/by-id/...`, `/dev/cu.usbmodem...`), or null
/// when the probe exposes none. `error.Unsupported` where no lookup exists for this host.
pub fn find(io: std.Io, serial: u64, out: []u8) !?[]const u8 {
    return switch (builtin.os.tag) {
        .windows => windows.find(serial, out),
        .linux => linux.find(io, serial, out),
        .macos => macos.find(io, serial, out),
        else => error.Unsupported,
    };
}

const uart = @This();

test "UART lookup reports unsupported on unimplemented platforms and null for absent serials" {
    var out: [64]u8 = undefined;
    if (builtin.os.tag != .windows and builtin.os.tag != .linux and builtin.os.tag != .macos) {
        try std.testing.expectError(error.Unsupported, uart.find(std.testing.io, 999999999999, &out));
        return;
    }
    const found = try uart.find(std.testing.io, 999999999999, &out);
    try std.testing.expect(found == null);
}
