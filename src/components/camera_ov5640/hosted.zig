//! A camera fed by a host input (RA8EMU-1011): a still picture, a clip, a
//! raw pipe or a webcam that the application opened from ra8_host. The input
//! hands over packed R, G, B bytes, three a pixel, and this wraps it as the
//! FrameSource the CEU reads: converted to the format the firmware last
//! wrote into the OV5640's FORMAT CONTROL register and scaled to the size it
//! programmed. The camera never opens a host file or device itself.
const std = @import("std");

const convert = @import("pixel_convert.zig");
const converted = @import("converted_source.zig");
const frame_source = @import("ra8_chip").periph.frame_source;
const gradient = @import("ra8_chip").periph.gradient_source;

/// OV5640 FORMAT CONTROL (0x4300): bits 7:4 pick the output format. 0x6 is
/// RGB565. 0x3 is YUV422, which the camera example writes (0x30), and the
/// model reads every other value as YUV422 too, the only other format the
/// converter produces.
pub fn formatFor(control: u8) convert.Format {
    return if (control >> 4 == 0x6) .rgb565 else .yuv422;
}

/// The FrameSource for a host input the application opened, or the
/// gradient when there is none (`input` is null). `input` also has
/// `label()` and `detail()`, which the report prints. The source owns the
/// input, and on an error this closes it.
pub fn wrap(allocator: std.mem.Allocator, input: anytype, format_control: *const u8) !frame_source.FrameSource {
    const opened = input orelse return gradient.source();
    errdefer opened.close();
    return Hosted(@TypeOf(opened.*)).open(allocator, opened, format_control, opened.label(), opened.detail());
}

/// The FrameSource over `Input`: a host object with `picture(self, when)`,
/// which returns a value with `width`, `height` and RGB888 `pixels` for a
/// capture armed at `when` emulated ns, and `close(self)`.
pub fn Hosted(comptime Input: type) type {
    return struct {
        const Self = @This();

        allocator: std.mem.Allocator,
        input: *Input,
        converted: converted.Converted,
        /// The sensor's FORMAT CONTROL byte, read again at every capture.
        format_control: *const u8,

        /// The source owns `input` from here on, and closing it closes the
        /// input. On an error the caller still owns `input` rationale.
        pub fn open(
            allocator: std.mem.Allocator,
            input: *Input,
            format_control: *const u8,
            label: []const u8,
            detail: []const u8,
        ) !frame_source.FrameSource {
            const self = try allocator.create(Self);
            // frame() reads the sensor register before each capture, on the
            // engine thread; opening never touches the board (RA8EMU-227).
            self.* = .{
                .allocator = allocator,
                .input = input,
                .converted = .{ .input = .{ .width = 0, .height = 0, .pixels = &.{} }, .format = .yuv422 },
                .format_control = format_control,
            };
            return .{ .context = self, .vtable = &vtable, .label = label, .detail = detail };
        }

        const vtable = frame_source.FrameSource.VTable{
            .frame = frame,
            .fill = fill,
            .close = close,
            .preview = preview,
        };

        fn preview(context: *anyopaque) ?frame_source.Preview {
            const self: *Self = @ptrCast(@alignCast(context));
            const pic = self.input.picture(0);
            const pixels = std.math.mul(usize, pic.width, pic.height) catch return null;
            const needed = std.math.mul(usize, pixels, 3) catch return null;
            if (needed == 0 or pic.pixels.len < needed) return null;
            return .{
                .width = pic.width,
                .height = pic.height,
                .pixels = pic.pixels[0..needed],
            };
        }

        fn frame(context: *anyopaque, when: u64, shape: frame_source.Shape) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const picture = self.input.picture(when);
            self.converted.input = .{ .width = picture.width, .height = picture.height, .pixels = picture.pixels };
            self.converted.format = formatFor(self.format_control.*);
            self.converted.source().frame(when, shape);
        }

        fn fill(context: *anyopaque, row: u32, column: u32, out: []u8) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.converted.source().fill(row, column, out);
        }

        fn close(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const allocator = self.allocator;
            self.input.close();
            allocator.destroy(self);
        }
    };
}

/// A host input with one line, red then green, that records what it is asked.
const Fake = struct {
    pixels: [6]u8 = .{ 255, 0, 0, 0, 255, 0 },
    asked: ?u64 = null,
    closed: bool = false,

    pub fn picture(self: *Fake, when: u64) convert.Frame {
        self.asked = when;
        return .{ .width = 2, .height = 1, .pixels = &self.pixels };
    }

    pub fn close(self: *Fake) void {
        self.closed = true;
    }
};

fn openTest(fake: *Fake, format_control: *const u8) !frame_source.FrameSource {
    return Hosted(Fake).open(std.testing.allocator, fake, format_control, "fake", "fake:0");
}

test "FORMAT CONTROL picks RGB565 for 0x6x and YUV422 otherwise" {
    try std.testing.expectEqual(convert.Format.rgb565, formatFor(0x6F));
    try std.testing.expectEqual(convert.Format.rgb565, formatFor(0x61));
    try std.testing.expectEqual(convert.Format.yuv422, formatFor(0x30));
    try std.testing.expectEqual(convert.Format.yuv422, formatFor(0x00));
}

test "the format is read again at each capture" {
    var fake: Fake = .{};
    var format_control: u8 = 0x6F;
    const source = try openTest(&fake, &format_control);
    defer source.close();
    format_control = 0x30;
    source.frame(0, .{ .width = 4, .lines = 1 });
    var line: [4]u8 = undefined;
    source.fill(0, 0, &line);
    const red = convert.Rgb{ .r = 255, .g = 0, .b = 0 };
    const green = convert.Rgb{ .r = 0, .g = 255, .b = 0 };
    try std.testing.expectEqualSlices(u8, &convert.yuyv(red, green), &line);
    format_control = 0x6F;
    source.frame(1, .{ .width = 4, .lines = 1 });
    source.fill(0, 0, &line);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0xF8, 0xE0, 0x07 }, &line);
}

test "each capture asks for the picture at its time, and closing closes the input" {
    var fake: Fake = .{};
    var format_control: u8 = 0x30;
    const source = try openTest(&fake, &format_control);
    try std.testing.expectEqualStrings("fake", source.label);
    try std.testing.expectEqualStrings("fake:0", source.detail);
    try std.testing.expectEqual(@as(?u64, null), fake.asked);
    source.frame(1234, .{ .width = 4, .lines = 1 });
    try std.testing.expectEqual(@as(?u64, 1234), fake.asked);
    source.close();
    try std.testing.expect(fake.closed);
}

test "preview rejects truncated or overflowing RGB888 frames" {
    const Trunc = struct {
        width: u32,
        height: u32,
        pixels: []const u8,
        pub fn picture(self: *@This(), _: u64) convert.Frame {
            return .{ .width = self.width, .height = self.height, .pixels = self.pixels };
        }
        pub fn close(_: *@This()) void {}
    };
    var format_control: u8 = 0x30;
    var short_in: Trunc = .{ .width = 4, .height = 4, .pixels = &.{ 1, 2, 3 } };
    const s1 = try Hosted(Trunc).open(std.testing.allocator, &short_in, &format_control, "t", "t:0");
    defer s1.close();
    try std.testing.expect(s1.preview() == null);

    var huge_in: Trunc = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32), .pixels = &.{ 1, 2, 3 } };
    const s2 = try Hosted(Trunc).open(std.testing.allocator, &huge_in, &format_control, "t", "t:1");
    defer s2.close();
    try std.testing.expect(s2.preview() == null);
}
