//! A FrameSource over one native RGB frame: the bytes come out converted
//! to the firmware's pixel format and scaled to the size it programmed.
//! Decoding sources hold one of these and swap `input` as their input
//! moves; the CEU only ever sees destination bytes.
const std = @import("std");

const convert = @import("pixel_convert.zig");
const frame_source = @import("ra8_chip").periph.frame_source;

pub const Converted = struct {
    input: convert.Frame,
    format: convert.Format,
    shape: frame_source.Shape = .{ .width = 0, .lines = 0 },

    pub fn source(self: *Converted) frame_source.FrameSource {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = frame_source.FrameSource.VTable{ .frame = frame, .fill = fill, .close = close };

    fn frame(context: *anyopaque, _: u64, shape: frame_source.Shape) void {
        const self: *Converted = @ptrCast(@alignCast(context));
        self.shape = shape;
    }

    fn fill(context: *anyopaque, row: u32, column: u32, out: []u8) void {
        const self: *Converted = @ptrCast(@alignCast(context));
        const shape = self.shape;
        for (out, 0..) |*byte, index| {
            const at = column + @as(u32, @intCast(index));
            byte.* = convert.byteAt(self.input, self.format, row, at, shape.width, shape.lines);
        }
    }

    fn close(_: *anyopaque) void {}
};

test "a converted source fills lines in RGB565, scaled to the shape" {
    const pixels = [_]u8{ 255, 0, 0, 0, 0, 255 };
    var converted = Converted{
        .input = .{ .width = 2, .height = 1, .pixels = &pixels },
        .format = .rgb565,
    };
    const source = converted.source();
    source.frame(0, .{ .width = 8, .lines = 2 });
    var line: [8]u8 = undefined;
    source.fill(1, 0, &line);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0xF8, 0x00, 0xF8, 0x1F, 0x00, 0x1F, 0x00 }, &line);
    var tail: [3]u8 = undefined;
    source.fill(0, 5, &tail);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x1F, 0x00 }, &tail);
    source.close();
}

test "a converted source fills lines in YUYV" {
    const pixels = [_]u8{ 255, 0, 0 };
    var converted = Converted{
        .input = .{ .width = 1, .height = 1, .pixels = &pixels },
        .format = .yuv422,
    };
    const source = converted.source();
    source.frame(0, .{ .width = 4, .lines = 1 });
    var line: [4]u8 = undefined;
    source.fill(0, 0, &line);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 82, 90, 82, 240 }, &line);
}
