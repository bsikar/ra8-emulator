//! The --usb-disk option: a blank volume, or a raw image read from the
//! host, plugged into the board's USB stick (RA8EMU-1020: the host read
//! lives here, not in the board).
const std = @import("std");

const disk_file = @import("ra8_host").disk_file;
const ra8_board = @import("ra8_board");
const usb = @import("ra8_board").usb;
const usb_plug = @import("ra8_board").usb.plug;

/// The disk bytes a spec names, owned by `allocator`.
pub fn load(allocator: std.mem.Allocator, io: std.Io, spec: []const u8) ![]u8 {
    if (std.mem.eql(u8, spec, usb_plug.blank_spec)) return usb_plug.blank(allocator);
    const disk = try disk_file.read(allocator, io, spec, usb_plug.max_image);
    errdefer allocator.free(disk);
    try usb_plug.check(disk);
    return disk;
}

/// What the option asked for, if anything: load it and plug it in, or say
/// on stderr why not.
pub fn apply(board_usb: *usb.Usb, allocator: std.mem.Allocator, io: std.Io, spec: ?[]const u8) !void {
    const named = spec orelse return;
    const disk = load(allocator, io, named) catch |err| {
        std.debug.print("--usb-disk {s}: {s}\n", .{ named, @errorName(err) });
        return err;
    };
    usb_plug.plug(board_usb, disk);
}

const test_io = std.testing.io;

test "blank needs no file" {
    const disk = try load(std.testing.allocator, test_io, ra8_board.usb.plug.blank_spec);
    defer std.testing.allocator.free(disk);
    try std.testing.expectEqual(ra8_board.usb.plug.blank_len, disk.len);
}

test "an image file is read whole" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(test_io, .{ .sub_path = "disk.img", .data = &(@as([1024]u8, @splat(0x7E))) });
    const path = try tmp.dir.realPathFileAlloc(test_io, "disk.img", std.testing.allocator);
    defer std.testing.allocator.free(path);
    const disk = try load(std.testing.allocator, test_io, path);
    defer std.testing.allocator.free(disk);
    try std.testing.expectEqual(@as(usize, 1024), disk.len);
    try std.testing.expectEqual(@as(u8, 0x7E), disk[1023]);
}

test "an image that is not whole sectors is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(test_io, .{ .sub_path = "odd.img", .data = &(@as([700]u8, @splat(0))) });
    const path = try tmp.dir.realPathFileAlloc(test_io, "odd.img", std.testing.allocator);
    defer std.testing.allocator.free(path);
    try std.testing.expectError(error.NotWholeSectors, load(std.testing.allocator, test_io, path));
}

test "a missing image file is refused" {
    try std.testing.expectError(error.FileNotFound, load(std.testing.allocator, test_io, "/nonexistent/ra8.img"));
}

test "no --usb-disk leaves the echo device in the jack" {
    var board_usb = usb.Usb{};
    try apply(&board_usb, std.testing.allocator, test_io, null);
    try std.testing.expect(!board_usb.echo.hasDisk());
}
