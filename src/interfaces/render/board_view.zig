//! The board view `--frame-out` writes (RA8EMU-73): the panel as the GLCDC
//! drove it, set into an EK-RA8D2 outline with the user LEDs in a strip
//! under it, lit in their own colour when the pin drives them on.
//!
//! The panel pixels are copied unchanged, so a frame hash taken from the
//! panel region still matches the GLCDC's own. The outline is drawn, not
//! a photo: the board colour, a black bezel and one square per LED.
const std = @import("std");

/// Board colour around the panel, ARGB8888.
const pcb: u32 = 0xFF1B4D2E;
/// The bezel ring drawn round the panel.
const bezel: u32 = 0xFF000000;
/// An LED the pin leaves off.
const dark: u32 = 0xFF3A3A3A;
/// Board margin round the panel, in pixels.
const margin: u32 = 16;
/// Height of the LED strip under the panel.
const strip: u32 = 32;
/// Side of one LED square, and the gap between squares.
const led_side: u32 = 12;
const led_gap: u32 = 12;
/// The EK-RA8D2 panel's size, used for the view when the run left no
/// frame: the board is still drawn, with its LEDs, round a dark panel.
pub const panel_width: u32 = 1024;
pub const panel_height: u32 = 600;

/// One user LED, read from the board by the session.
pub const Led = @import("ra8_session").board.leds.Led;

pub const Size = struct { width: u32, height: u32 };

/// The view's size for a panel of `width` x `height`.
pub fn size(width: u32, height: u32) Size {
    return .{ .width = width + 2 * margin, .height = height + 2 * margin + strip };
}

/// RGB565 widened to opaque ARGB8888, low bits filled from the high ones.
fn argbOf(rgb565: u16) u32 {
    const r5: u32 = (rgb565 >> 11) & 0x1F;
    const g6: u32 = (rgb565 >> 5) & 0x3F;
    const b5: u32 = rgb565 & 0x1F;
    const r = (r5 << 3) | (r5 >> 2);
    const g = (g6 << 2) | (g6 >> 4);
    const b = (b5 << 3) | (b5 >> 2);
    return 0xFF000000 | (r << 16) | (g << 8) | b;
}

/// Draw the view into `canvas`, which holds size(width, height) pixels.
pub fn compose(canvas: []u32, panel: []const u32, width: u32, height: u32, leds: []const Led) void {
    const view = size(width, height);
    std.debug.assert(canvas.len == @as(usize, view.width) * view.height);
    std.debug.assert(panel.len == @as(usize, width) * height);
    @memset(canvas, pcb);
    fill(canvas, view.width, margin - 1, margin - 1, width + 2, height + 2, bezel);
    for (0..height) |row| {
        const from = row * width;
        const to = (row + margin) * view.width + margin;
        @memcpy(canvas[to .. to + width], panel[from .. from + width]);
    }
    const top = height + 2 * margin + (strip - led_side) / 2 - margin / 2;
    for (leds, 0..) |led, i| {
        const left = @as(u64, margin) + @as(u64, i) * (led_side + led_gap);
        if (left + led_side > view.width) break;
        fill(canvas, view.width, @intCast(left), top, led_side, led_side, if (led.on) argbOf(led.rgb565) else dark);
    }
}

/// The colour at (x, y) of a view `stride` pixels wide.
fn at(canvas: []const u32, stride: u32, x: u32, y: u32) u32 {
    return canvas[@as(usize, y) * stride + x];
}

fn fill(canvas: []u32, stride: u32, x: u32, y: u32, w: u32, h: u32, colour: u32) void {
    for (y..y + h) |row| {
        const start = row * stride + x;
        @memset(canvas[start .. start + w], colour);
    }
}

test "the view adds the margin on every side and the LED strip below" {
    const got = size(4, 2);
    try std.testing.expectEqual(@as(u32, 4 + 2 * margin), got.width);
    try std.testing.expectEqual(@as(u32, 2 + 2 * margin + strip), got.height);
}

test "RGB565 widens to opaque ARGB with the high bits copied low" {
    try std.testing.expectEqual(@as(u32, 0xFF0000FF), argbOf(0x001F));
    try std.testing.expectEqual(@as(u32, 0xFF00FF00), argbOf(0x07E0));
    try std.testing.expectEqual(@as(u32, 0xFFFF0000), argbOf(0xF800));
    try std.testing.expectEqual(@as(u32, 0xFF000000), argbOf(0));
}

fn composed(canvas: []u32, leds: []const Led) void {
    const panel = [_]u32{ 0xFF112233, 0xFF445566, 0xFF778899, 0xFFAABBCC, 0xFF010203, 0xFF040506 };
    compose(canvas, &panel, 3, 2, leds);
}

test "the panel pixels land unchanged inside the bezel" {
    const view_size = comptime size(3, 2);
    var canvas: [view_size.width * view_size.height]u32 = undefined;
    composed(&canvas, &.{});
    const m = margin;
    try std.testing.expectEqual(@as(u32, 0xFF112233), at(&canvas, view_size.width, m, m));
    try std.testing.expectEqual(@as(u32, 0xFF778899), at(&canvas, view_size.width, m + 2, m));
    try std.testing.expectEqual(@as(u32, 0xFF040506), at(&canvas, view_size.width, m + 2, m + 1));
    try std.testing.expectEqual(bezel, at(&canvas, view_size.width, m - 1, m - 1));
    try std.testing.expectEqual(bezel, at(&canvas, view_size.width, m + 3, m + 2));
    try std.testing.expectEqual(pcb, at(&canvas, view_size.width, 0, 0));
}

test "a driven LED shows its colour and an idle one stays dark" {
    const view_size = comptime size(64, 1);
    var canvas: [view_size.width * view_size.height]u32 = undefined;
    const panel = @as([64]u32, @splat(0xFF000000));
    compose(&canvas, &panel, 64, 1, &.{ .{ .rgb565 = 0x001F, .on = true }, .{ .rgb565 = 0xF800, .on = false } });
    const top = 1 + 2 * margin + (strip - led_side) / 2 - margin / 2;
    const first = margin + 1;
    const second = margin + led_side + led_gap + 1;
    try std.testing.expectEqual(@as(u32, 0xFF0000FF), at(&canvas, view_size.width, first, top + 1));
    try std.testing.expectEqual(dark, at(&canvas, view_size.width, second, top + 1));
    try std.testing.expectEqual(pcb, at(&canvas, view_size.width, second + led_side, top + 1));
}

test "an LED that would fall off the edge is left out" {
    const view_size = comptime size(3, 2);
    var canvas: [view_size.width * view_size.height]u32 = undefined;
    const lit = Led{ .rgb565 = 0x07E0, .on = true };
    composed(&canvas, &.{ lit, lit, lit, lit });
    try std.testing.expectEqual(pcb, at(&canvas, view_size.width, view_size.width - 1, view_size.height - 1));
}
