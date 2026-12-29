//! Host-pipe integration tests for the GT911 touch controller.
const std = @import("std");

const cli_app = @import("cli_app");
const ra8 = @import("ra8");

const gt911 = ra8.components.gt911;
const gpio = ra8.chip.periph.gpio;
const host_bytes = cli_app.cli.host.bytes;

/// Writes all of `bytes` to a pipe end, as the host side of the test.
fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
    const end: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = @import("builtin").os.tag != .windows } };
    try end.writeStreamingAll(std.testing.io, bytes);
}

fn point(panel: *gt911.Panel) [gt911.record.bytes]u8 {
    var buffer: [gt911.record.bytes]u8 = undefined;
    _ = panel.read(buffer[0..]);
    return buffer;
}

/// Read status then the point record the way a driver frame does, and ack.
fn frame(panel: *gt911.Panel) ?gt911.Contact {
    panel.stop();
    panel.write(0x81);
    panel.write(0x4E);
    var state: [1]u8 = undefined;
    _ = panel.read(state[0..]);
    panel.stop();
    if (state[0] & gt911.status.ready == 0) return null;
    panel.write(0x81);
    panel.write(0x4F);
    const record = point(panel);
    panel.stop();
    panel.write(0x81);
    panel.write(0x4E);
    panel.write(0x00);
    panel.stop();
    return .{
        .x = @as(u16, record[gt911.record.x_msb]) << 8 | record[gt911.record.x_lsb],
        .y = @as(u16, record[gt911.record.y_msb]) << 8 | record[gt911.record.y_lsb],
    };
}

test "host touches on a pipe reach the panel's point reads during a run" {
    const ends = try ra8.host.pipe_pair.create(.{ .nonblocking = true });
    defer ra8.host.read.close(ends[1]);
    var input = gt911.host.Input{ .source = host_bytes.of(ends[0]) };
    defer ra8.host.read.close(ends[0]);
    var panel = gt911.Panel{};
    var pins = gpio.Gpio.init();
    try send(ends[1], "down 120,340\nmove 130,3");
    input.poll(&panel, &pins);
    try std.testing.expectEqual(gt911.Contact{ .x = 120, .y = 340 }, frame(&panel).?);
    try std.testing.expectEqual(@as(?gt911.Contact, null), frame(&panel));
    try send(ends[1], "50\nup\n\n");
    input.poll(&panel, &pins);
    try std.testing.expectEqual(gt911.Contact{ .x = 130, .y = 350 }, frame(&panel).?);
    try std.testing.expectEqual(@as(?gt911.Contact, null), frame(&panel));
    try std.testing.expectEqual(@as(u32, 2), input.taken);
    try std.testing.expectEqual(@as(u32, 0), input.refused);
    try std.testing.expect(input.source != null);
}

test "the end of a host touch file stops the polling" {
    const ends = try ra8.host.pipe_pair.create(.{ .nonblocking = true });
    var input = gt911.host.Input{ .source = host_bytes.of(ends[0]) };
    defer ra8.host.read.close(ends[0]);
    var panel = gt911.Panel{};
    var pins = gpio.Gpio.init();
    try send(ends[1], "1,2\n");
    ra8.host.read.close(ends[1]);
    input.poll(&panel, &pins);
    try std.testing.expect(input.source == null);
    try std.testing.expectEqual(gt911.Contact{ .x = 1, .y = 2 }, frame(&panel).?);
}
