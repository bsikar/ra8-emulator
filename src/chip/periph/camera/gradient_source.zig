//! The default camera source: the diagonal gradient the CEU always painted,
//! byte (x + y) & 0xFF of the destination buffer, so a real grab always
//! varies and a min/max/mean over it is never degenerate. It holds no state
//! and ignores the time, so every frame is the same frame.
const std = @import("std");

const frame_source = @import("frame_source.zig");

const chip_root = @import("../../root.zig");

pub const pattern = struct {
    pub const mask: u32 = 0xFF;
    /// The gradient repeats every 256 bytes, so one chunk fills any line.
    pub const chunk: u32 = 256;
};

/// The gradient as a FrameSource. It has no state, so no context either.
pub fn source() frame_source.FrameSource {
    return .{ .context = undefined, .vtable = &vtable };
}

const vtable = frame_source.FrameSource.VTable{
    .frame = frame,
    .fill = fill,
    .close = close,
    .preview = preview,
};

const preview_w = 160;
const preview_h = 120;
const preview_pixels: [preview_w * preview_h * 3]u8 = blk: {
    @setEvalBranchQuota(preview_w * preview_h * 10);
    var pixels: [preview_w * preview_h * 3]u8 = undefined;
    for (0..preview_h) |y| {
        for (0..preview_w) |x| {
            const b: u8 = @truncate((x +% y) & pattern.mask);
            const i = (y * preview_w + x) * 3;
            pixels[i] = b;
            pixels[i + 1] = b;
            pixels[i + 2] = b;
        }
    }
    break :blk pixels;
};

fn preview(_: *anyopaque) ?frame_source.Preview {
    return .{
        .width = preview_w,
        .height = preview_h,
        .pixels = &preview_pixels,
    };
}

fn frame(_: *anyopaque, _: u64, _: frame_source.Shape) void {}

fn fill(_: *anyopaque, row: u32, column: u32, out: []u8) void {
    for (out, 0..) |*byte, index| {
        byte.* = @truncate((column +% row +% @as(u32, @intCast(index))) & pattern.mask);
    }
}

fn close(_: *anyopaque) void {}

const ceu = chip_root.periph.ceu;

const gradient = ceu.camera.gradient;

test "the gradient is (column + row + index) & 0xFF and ignores the time" {
    const t_source = gradient.source();
    t_source.frame(0, .{ .width = 4, .lines = 2 });
    var line: [4]u8 = undefined;
    t_source.fill(3, 250, &line);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 253, 254, 255, 0 }, &line);
    t_source.frame(999_999, .{ .width = 4, .lines = 2 });
    var again: [4]u8 = undefined;
    t_source.fill(3, 250, &again);
    try std.testing.expectEqualSlices(u8, &line, &again);
    t_source.close();
}

test "a CEU starts on the gradient source and keeps the old pattern constants" {
    const fresh = ceu.Ceu.init();
    try std.testing.expectEqual(gradient.source().vtable, fresh.source.vtable);
    try std.testing.expectEqual(@as(u32, 256), ceu.pattern.chunk);
    try std.testing.expectEqual(@as(u32, 0xFF), ceu.pattern.mask);
}
