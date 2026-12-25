//! `--frame-out PATH`: what the panel shows when the run ends, as a PNG
//! (RA8EMU-73). It scans the GLCDC once more with a capture armed on the
//! output stage, after the report has printed, so the report is unchanged.
//! A run that left no frame still gets the board view, round a dark panel.
//! The PNG is the board view: the panel inside the EK-RA8D2 outline with
//! the user LEDs as the pins left them (board_view.zig).
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const board_leds = @import("ra8_session").board.leds;
const board_view = @import("ra8_render").board_view;
const cli = @import("cli.zig");
const eink = @import("ra8_components").eink;
const png = @import("ra8_render").png;
const ra8_board = @import("ra8_board");
const ra8_components = @import("ra8_components");

/// The panel's size, the size of the view that was written, and whether
/// the GLCDC gave a frame (when it did not, the panel is drawn dark).
pub const Saved = struct { width: u32, height: u32, view: board_view.Size, frame: bool, eink: bool = false };

fn checkedPixels(width: u32, height: u32) png.Error!usize {
    return std.math.mul(usize, width, height) catch png.Error.BadShape;
}

fn checkedRgbaBytes(count: usize) png.Error!usize {
    return std.math.mul(usize, count, png.bytes_per_pixel) catch png.Error.BadShape;
}

/// A panel has no transparency: what reaches the glass is the colour, so
/// every pixel goes out opaque. `rgba` holds four bytes per pixel.
fn opaqueRgba(pixels: []const u32, rgba: []u8) png.Error!void {
    try png.fromArgb(pixels, rgba);
    var at: usize = 3;
    while (at < rgba.len) : (at += png.bytes_per_pixel) {
        rgba[at] = 0xFF;
    }
}

/// Scan the panel into a buffer and write the board view to `path` as a
/// PNG. A run with no frame (an LED-only example) still gets the view,
/// with the LEDs as the pins left them round a dark panel.
pub fn save(allocator: std.mem.Allocator, io: std.Io, board: *Board, path: []const u8, panel_only: bool) !Saved {
    if (board.asks.attached_eink) |panel| return saveEink(allocator, io, panel, path);
    const unit = &board.display;
    const scanned = unit.panelWidth() != 0 and unit.panelHeight() != 0;
    const width = if (scanned) unit.panelWidth() else board_view.panel_width;
    const height = if (scanned) unit.panelHeight() else board_view.panel_height;
    const pixels = try allocator.alloc(u32, try checkedPixels(width, height));
    defer allocator.free(pixels);
    @memset(pixels, 0);
    const frame = scanned and scan(board, pixels, width, height);
    if (!frame) @memset(pixels, 0);
    // No GLCDC frame: the board's own e-ink panel, once refreshed (RA8EMU-591).
    if (!frame and board.panel.refreshes != 0) return saveEink(allocator, io, &board.panel, path);
    const view = if (panel_only)
        board_view.Size{ .width = width, .height = height }
    else
        board_view.size(width, height);
    if (panel_only) {
        try write(allocator, io, pixels, view, path);
    } else {
        const canvas = try allocator.alloc(u32, try checkedPixels(view.width, view.height));
        defer allocator.free(canvas);
        board_view.compose(canvas, pixels, width, height, &board_leds.of(board));
        try write(allocator, io, canvas, view, path);
    }
    return .{ .width = width, .height = height, .view = view, .frame = frame };
}

fn scan(board: *Board, pixels: []u32, width: u32, height: u32) bool {
    const unit = &board.display;
    unit.output.capture = .{ .pixels = pixels, .width = width, .height = height };
    defer unit.output.capture = null;
    return unit.scanOut() != null;
}

/// Save the requested e-ink panel's refreshed glass, as grey pixels.
fn saveEink(allocator: std.mem.Allocator, io: std.Io, panel: *const eink.Panel, path: []const u8) !Saved {
    const width: u32 = panel.planes.geometry.width;
    const height: u32 = panel.planes.geometry.height;
    const view = board_view.Size{ .width = width, .height = height };
    const pixel_count = try checkedPixels(width, height);
    const rgba = try allocator.alloc(u8, try checkedRgbaBytes(pixel_count));
    defer allocator.free(rgba);
    if (panel.planes.glass.pixels.len == 0) {
        const black = [_]u8{ 0, 0, 0, 0xFF };
        for (0..pixel_count) |at| {
            const start = at * png.bytes_per_pixel;
            @memcpy(rgba[start..][0..png.bytes_per_pixel], &black);
        }
    } else try grayRgba(panel.planes.glass.pixels, rgba);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var staging: [4096]u8 = undefined;
    var writer = file.writer(io, &staging);
    try png.encode(allocator, &writer.interface, width, height, rgba);
    try writer.interface.flush();
    return .{ .width = width, .height = height, .view = view, .frame = panel.refreshes != 0, .eink = true };
}

/// Expand 8-bit glass samples into opaque, equal-channel RGB pixels.
pub fn grayRgba(pixels: []const u8, rgba: []u8) png.Error!void {
    const needed = try checkedRgbaBytes(pixels.len);
    if (rgba.len != needed) return png.Error.BadShape;
    for (pixels, 0..) |gray, index| {
        const at = index * png.bytes_per_pixel;
        rgba[at] = gray;
        rgba[at + 1] = gray;
        rgba[at + 2] = gray;
        rgba[at + 3] = 0xFF;
    }
}

fn write(allocator: std.mem.Allocator, io: std.Io, canvas: []const u32, view: board_view.Size, path: []const u8) !void {
    const rgba = try allocator.alloc(u8, try checkedRgbaBytes(canvas.len));
    defer allocator.free(rgba);
    try opaqueRgba(canvas, rgba);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var staging: [4096]u8 = undefined;
    var writer = file.writer(io, &staging);
    try png.encode(allocator, &writer.interface, view.width, view.height, rgba);
    try writer.interface.flush();
}

/// One line for the end of the run: what went into the view, and where.
pub fn report(out: anytype, io: std.Io, board: *Board, path: ?[]const u8, panel_only: bool) !void {
    const target = path orelse return;
    const saved = try save(std.heap.page_allocator, io, board, target, panel_only);
    if (saved.eink) {
        if (!saved.frame) return out.print("frame-out: no e-ink refresh, the {d}x{d} grey glass written to {s}\n", .{
            saved.width, saved.height, target,
        });
        return out.print(
            "frame-out: {d}x{d} grey e-ink glass written to {s}\n",
            .{
                saved.width,
                saved.height,
                target,
            },
        );
    }
    if (!saved.frame) {
        if (panel_only) return out.print("frame-out: no panel frame, a dark {d}x{d} panel written to {s}\n", .{
            saved.view.width, saved.view.height, target,
        });
        return out.print("frame-out: no panel frame, the LEDs on a {d}x{d} board view written to {s}\n", .{
            saved.view.width, saved.view.height, target,
        });
    }
    if (panel_only) return out.print(
        "frame-out: {d}x{d} panel written to {s}\n",
        .{
            saved.width,
            saved.height,
            target,
        },
    );
    try out.print("frame-out: {d}x{d} panel on a {d}x{d} board view written to {s}\n", .{
        saved.width, saved.height, saved.view.width, saved.view.height, target,
    });
}

test "a saved frame goes out opaque whatever alpha the mixer left" {
    const pixels = [_]u32{ 0x0012_3456, 0x80AB_CDEF };
    var rgba: [8]u8 = undefined;
    try opaqueRgba(&pixels, &rgba);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x12, 0x34, 0x56, 0xFF, 0xAB, 0xCD, 0xEF, 0xFF }, &rgba);
}

test "--frame-out takes a path and is off by default" {
    try std.testing.expectEqual(@as(?[]const u8, null), (try cli.parse(&[_][]const u8{ "emu", "a.elf" })).frame_out);
    const given = try cli.parse(&[_][]const u8{ "emu", "a.elf", "--frame-out", "panel.png" });
    try std.testing.expectEqualStrings("panel.png", given.frame_out.?);
    try std.testing.expectError(error.MissingValue, cli.parse(&[_][]const u8{ "emu", "a.elf", "--frame-out" }));
    const panel_only = try cli.parse(&[_][]const u8{ "emu", "a.elf", "--panel-only" });
    try std.testing.expect(panel_only.panel_only);
}

test "--eink-log takes a path and is off by default" {
    try std.testing.expectEqual(@as(?[]const u8, null), (try cli.parse(&[_][]const u8{
        "emu",
        "a.elf",
    })).frames.eink_log);
    const given = try cli.parse(&[_][]const u8{ "emu", "a.elf", "--eink-log", "refresh.jsonl" });
    try std.testing.expectEqualStrings("refresh.jsonl", given.frames.eink_log.?);
    try std.testing.expectError(error.MissingValue, cli.parse(&[_][]const u8{ "emu", "a.elf", "--eink-log" }));
}

test "no path means no line and no file" {
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try report(&buffer.writer, std.testing.io, undefined, null, false);
    try std.testing.expectEqual(@as(usize, 0), buffer.written().len);
}

test "a run with no panel frame still writes the board view with its LEDs" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "view.png" });
    defer std.testing.allocator.free(path);
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try report(&buffer.writer, std.testing.io, &board, path, false);
    try std.testing.expect(
        std.mem.startsWith(u8, buffer.written(), "frame-out: no panel frame, the LEDs on a 1056x664 board view"),
    );
    var magic: [8]u8 = undefined;
    var view = try dir.dir.openFile(std.testing.io, "view.png", .{});
    defer view.close(std.testing.io);
    _ = try view.readPositionalAll(std.testing.io, &magic, 0);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", &magic);
}

test "--panel-only writes the dark fallback panel at its own size" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "panel.png" });
    defer std.testing.allocator.free(path);
    const saved = try save(std.testing.allocator, std.testing.io, &board, path, true);
    try std.testing.expect(!saved.frame);
    try std.testing.expectEqual(@as(u32, 1024), saved.view.width);
    try std.testing.expectEqual(@as(u32, 600), saved.view.height);
    try std.testing.expectEqual(saved.width, saved.view.width);
    try std.testing.expectEqual(saved.height, saved.view.height);
    var file = try dir.dir.openFile(std.testing.io, "panel.png", .{});
    defer file.close(std.testing.io);
    var header: [24]u8 = undefined;
    _ = try file.readPositionalAll(std.testing.io, &header, 0);
    try std.testing.expectEqualSlices(u8, "\x89PNG\r\n\x1a\n", header[0..8]);
    try std.testing.expectEqual(@as(u32, 1024), std.mem.readInt(u32, header[16..20], .big));
    try std.testing.expectEqual(@as(u32, 600), std.mem.readInt(u32, header[20..24], .big));
}

test "attached e-ink frame-out writes the refreshed glass as grey PNG pixels" {
    const proto = ra8_components.eink.wire;
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.asks.attached_eink = &board.panel;
    board.panel.planes.resize(.{ .width = 128, .height = 128 });

    const panel = board.asks.attached_eink.?;
    word(panel, proto.preamble.command);
    word(panel, @backingInt(proto.Command.load_area));
    for ([_]u16{ 0x0030, 0, 0, 2, 1, 0x2211 }) |value| {
        word(panel, proto.preamble.write);
        word(panel, value);
    }
    word(panel, proto.preamble.command);
    word(panel, @backingInt(proto.Command.display_area));
    for ([_]u16{ 0, 0, 2, 1, 2 }) |value| {
        word(panel, proto.preamble.write);
        word(panel, value);
    }

    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "eink.png" });
    defer std.testing.allocator.free(path);
    const saved = try save(std.testing.allocator, std.testing.io, &board, path, false);
    try std.testing.expect(saved.frame);
    try std.testing.expectEqual(@as(u32, 128), saved.width);

    const bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        path,
        std.testing.allocator,
        .limited(1024 * 1024),
    );
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualSlices(u8, &png.signature, bytes[0..8]);
    const idat_len = std.mem.readInt(u32, bytes[33..37], .big);
    try std.testing.expectEqualStrings("IDAT", bytes[37..41]);
    var compressed: std.Io.Reader = .fixed(bytes[41 .. 41 + idat_len]);
    var raw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer raw.deinit();
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&compressed, .zlib, &window);
    _ = try inflate.reader.streamRemaining(&raw.writer);
    try std.testing.expectEqual(@as(u8, 0), raw.written()[0]);
    try std.testing.expectEqualSlices(u8, &[_]u8{
        0x11,
        0x11,
        0x11,
        0xFF,
        0x22,
        0x22,
        0x22,
        0xFF,
    }, raw.written()[1..9]);
}

fn word(panel: anytype, value: u16) void {
    _ = panel.exchange(@intCast(value >> 8));
    _ = panel.exchange(@intCast(value & 0xFF));
}

test "with no attach and no GLCDC frame, frame-out saves the board's refreshed e-ink glass" {
    const proto = ra8_components.eink.wire;
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.panel.planes.resize(.{ .width = 16, .height = 8 });
    const panel = &board.panel;
    word(panel, proto.preamble.command);
    word(panel, @backingInt(proto.Command.load_area));
    for ([_]u16{ 0x0030, 0, 0, 2, 1, 0x2211 }) |value| {
        word(panel, proto.preamble.write);
        word(panel, value);
    }
    word(panel, proto.preamble.command);
    word(panel, @backingInt(proto.Command.display_area));
    for ([_]u16{ 0, 0, 2, 1, 2 }) |value| {
        word(panel, proto.preamble.write);
        word(panel, value);
    }

    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "board_eink.png" });
    defer std.testing.allocator.free(path);
    const saved = try save(std.testing.allocator, std.testing.io, &board, path, false);
    try std.testing.expect(saved.eink);
    try std.testing.expect(saved.frame);
    try std.testing.expectEqual(@as(u32, 16), saved.width);
    try std.testing.expectEqual(@as(u32, 8), saved.height);
}

test "an unrefreshed board panel leaves frame-out on the board view" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    const root = try dir.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fs.path.join(std.testing.allocator, &.{ root, "view.png" });
    defer std.testing.allocator.free(path);
    const saved = try save(std.testing.allocator, std.testing.io, &board, path, false);
    try std.testing.expect(!saved.eink);
    try std.testing.expect(!saved.frame);
}

test "frame-out checked size helpers reject byte count overflow and shape mismatch" {
    try std.testing.expectError(png.Error.BadShape, checkedRgbaBytes(std.math.maxInt(usize)));
    var small: [3]u8 = undefined;
    try std.testing.expectError(png.Error.BadShape, grayRgba(&.{0xAA}, &small));
}
