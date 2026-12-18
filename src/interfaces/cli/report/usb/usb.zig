//! What the scripted host on the USBFS jack got out of the device: how far
//! enumeration went, and the descriptors it was handed on the way.
const std = @import("std");

pub const cable = @import("cable.zig");
const ra8_chip = @import("ra8_chip");
const usbfs_host = @import("ra8_chip").periph.usbfs.host;

/// Silent until the pull-up put a device on the jack.
pub fn section(host: *const usbfs_host.Host, out: anytype) !void {
    if (host.step == .waiting) return;
    try out.print("USBFS host: enumeration {s}", .{@tagName(host.step)});
    if (host.step == .failed) try out.print(" on {s}", .{@tagName(host.failed_on)});
    if (host.step != .configured) try out.print(" after {d} boundary(ies) on that step", .{host.waited});
    try out.writeAll("\n");
    try descriptor("device", &host.device, out);
    try descriptor("config", host.configuration(), out);
    try text("product", &host.product, out);
    if (host.step != .configured) return;
    try out.writeAll("USBFS host: configuration value ");
    if (host.config_answer == .stall) try out.writeAll("stall") else try out.print("{d}", .{host.config_value[0]});
    try out.writeAll(", status ");
    if (host.status_answer == .stall) {
        try out.writeAll("stall");
    } else {
        try out.print("{x:0>2} {x:0>2}", .{ host.status[0], host.status[1] });
    }
    try out.print(", SET_INTERFACE {s}\n", .{@tagName(host.interface)});
    if (host.halt_set == .none) return;
    try out.print("USBFS host: ENDPOINT_HALT set {s}, clear {s}\n", .{
        @tagName(host.halt_set), @tagName(host.halt_clear),
    });
}

/// The bytes as the host received them; nothing when none came back.
fn descriptor(name: []const u8, bytes: []const u8, out: anytype) !void {
    if (bytes[0] == 0) return;
    try out.print("USBFS host: {s} descriptor", .{name});
    for (bytes) |byte| {
        try out.print(" {x:0>2}", .{byte});
    }
    try out.writeAll("\n");
}

/// A string descriptor as text: the UTF-16LE code units after its header,
/// with anything outside printable ASCII shown as '?'. Nothing when none came.
fn text(name: []const u8, bytes: []const u8, out: anytype) !void {
    const length = @min(bytes[0], bytes.len);
    if (length < 2) return;
    try out.print("USBFS host: {s} \"", .{name});
    var i: usize = 2;
    while (i + 1 < length) : (i += 2) {
        const unit = std.mem.readInt(u16, bytes[i..][0..2], .little);
        try out.writeByte(if (unit >= 0x20 and unit < 0x7F) @intCast(unit) else '?');
    }
    try out.writeAll("\"\n");
}

const Host = ra8_chip.periph.usbfs.host.Host;

/// The rendered section: up to 512 bytes, kept by value.
const Text = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    fn constSlice(self: *const Text) []const u8 {
        return self.buffer[0..self.len];
    }
};

fn render(host: *const Host) !Text {
    var rendered: Text = .{};
    var out: std.Io.Writer = .fixed(&rendered.buffer);
    try section(host, &out);
    rendered.len = out.end;
    return rendered;
}

test "nothing while no device is on the jack" {
    const host = Host{};
    const rendered = try render(&host);
    try std.testing.expectEqual(@as(usize, 0), rendered.len);
}

test "a stalled step names itself and how long it waited" {
    var host = Host{ .step = .device_descriptor, .waited = 20 };
    const rendered = try render(&host);
    try std.testing.expectEqualStrings(
        "USBFS host: enumeration device_descriptor after 20 boundary(ies) on that step\n",
        rendered.constSlice(),
    );
}

test "a failed script names the step it gave up on" {
    var host = Host{ .step = .failed, .failed_on = .get_status, .waited = 21 };
    const rendered = try render(&host);
    try std.testing.expectEqualStrings(
        "USBFS host: enumeration failed on get_status after 21 boundary(ies) on that step\n",
        rendered.constSlice(),
    );
}

test "a configured device prints both descriptors" {
    var host = Host{ .step = .configured };
    host.device[0] = 0x12;
    host.device[1] = 0x01;
    host.config[0] = 0x09;
    host.config[1] = 0x02;
    const rendered = try render(&host);
    try std.testing.expect(std.mem.startsWith(u8, rendered.constSlice(), "USBFS host: enumeration configured\n"));
    try std.testing.expect(std.mem.indexOf(u8, rendered.constSlice(), "device descriptor 12 01 00") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.constSlice(), "config descriptor 09 02 00") != null);
}

test "a configured device prints its configuration value and status" {
    var host = Host{ .step = .configured, .config_value = .{1}, .status = .{ 1, 0 }, .interface = .stall };
    host.device[0] = 0x12;
    const rendered = try render(&host);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            rendered.constSlice(),
            "configuration value 1, status 01 00, SET_INTERFACE stall\n",
        ) != null,
    );
}

test "a refused GET_CONFIGURATION and GET_STATUS print as stall" {
    var host = Host{ .step = .configured, .config_answer = .stall, .status_answer = .stall, .interface = .ack };
    const rendered = try render(&host);
    try std.testing.expect(
        std.mem.indexOf(
            u8,
            rendered.constSlice(),
            "configuration value stall, status stall, SET_INTERFACE ack\n",
        ) != null,
    );
}

test "a step short of configured prints no configuration value" {
    var host = Host{ .step = .get_status, .waited = 3 };
    const rendered = try render(&host);
    try std.testing.expect(std.mem.indexOf(u8, rendered.constSlice(), "configuration value") == null);
}

test "the product string prints as text" {
    var host = Host{ .step = .configured };
    @memcpy(host.product[0..8], &[8]u8{ 8, 3, 'R', 0, 'A', 0, '8', 0 });
    const rendered = try render(&host);
    try std.testing.expect(std.mem.indexOf(u8, rendered.constSlice(), "USBFS host: product \"RA8\"\n") != null);
}

test "a character outside printable ASCII prints as a question mark" {
    var host = Host{ .step = .configured };
    @memcpy(host.product[0..6], &[6]u8{ 6, 3, 'A', 0, 0xE9, 0 });
    const rendered = try render(&host);
    try std.testing.expect(std.mem.indexOf(u8, rendered.constSlice(), "product \"A?\"") != null);
}

test "the halt answers print once the host sent them" {
    var host = Host{ .step = .configured, .halt_set = .ack, .halt_clear = .stall };
    const rendered = try render(&host);
    try std.testing.expect(
        std.mem.indexOf(u8, rendered.constSlice(), "USBFS host: ENDPOINT_HALT set ack, clear stall\n") != null,
    );
}

test "no halt line when the device listed no endpoint" {
    const host = Host{ .step = .configured };
    const rendered = try render(&host);
    try std.testing.expect(std.mem.indexOf(u8, rendered.constSlice(), "ENDPOINT_HALT") == null);
}

test {
    _ = cable;
}
