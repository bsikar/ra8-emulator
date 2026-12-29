//! A camera fed by a host input (RA8EMU-1011): a still picture, a clip, a
//! raw pipe or a webcam that the application opened from ra8_host. The input
//! hands over packed R, G, B bytes, three a pixel, and this wraps it as the
//! FrameSource the CEU reads: converted to the format the firmware last
//! wrote into the OV5640's FORMAT CONTROL register and scaled to the size it
//! programmed, or emitting the OV5640 color-bar test pattern when 0x503D bit 7
//! is enabled. The camera never opens a host file or device itself.
const std = @import("std");

const convert = @import("pixel_convert.zig");
const converted = @import("converted_source.zig");
const frame_source = @import("ra8_chip").periph.frame_source;
const gradient = @import("ra8_chip").periph.gradient_source;
const sccb = @import("sccb.zig");

/// Eight standard OV5640 vertical color bars (white, yellow, cyan, green,
/// magenta, red, blue, black) as an 8x1 RGB888 strip scaled to any output.
pub const color_bar_pixels = [_]u8{
    255, 255, 255,
    255, 255, 0,
    0,   255, 255,
    0,   255, 0,
    255, 0,   255,
    255, 0,   0,
    0,   0,   255,
    0,   0,   0,
};

pub fn colorBarFrame() convert.Frame {
    return .{ .width = 8, .height = 1, .pixels = &color_bar_pixels };
}

fn colorBarsActive(test_pattern: ?*const u8) bool {
    const ptr = test_pattern orelse return false;
    return (ptr.* & sccb.test_mode.enable) != 0;
}

fn frameOf(pic: anytype) convert.Frame {
    return .{ .width = pic.width, .height = pic.height, .pixels = pic.pixels };
}

fn previewFrame(pic: anytype) ?frame_source.Preview {
    const pixels = std.math.mul(usize, pic.width, pic.height) catch return null;
    const needed = std.math.mul(usize, pixels, 3) catch return null;
    if (needed == 0 or pic.pixels.len < needed) return null;
    return .{ .width = pic.width, .height = pic.height, .pixels = pic.pixels[0..needed] };
}

/// OV5640 FORMAT CONTROL (0x4300): bits 7:4 pick the output format. 0x6 is
/// RGB565. 0x3 is YUV422, and every other value converts as YUV422.
pub fn formatFor(control: u8) convert.Format {
    return if (control >> 4 == 0x6) .rgb565 else .yuv422;
}

/// The FrameSource for a host input the application opened, or the gradient
/// when there is none (`input` is null).
pub fn wrap(allocator: std.mem.Allocator, input: anytype, format_control: *const u8) !frame_source.FrameSource {
    const opened = input orelse return gradient.source();
    errdefer opened.close();
    return Hosted(@TypeOf(opened.*)).open(allocator, opened, format_control, opened.label(), opened.detail());
}

/// Sensor-aware wrapper that also observes OV5640 0x503D test pattern control.
pub fn wrapSensor(
    allocator: std.mem.Allocator,
    input: anytype,
    sensor: *const sccb.Sensor,
) !frame_source.FrameSource {
    const opened = input orelse return gradient.source();
    errdefer opened.close();
    return Hosted(@TypeOf(opened.*)).openWithSensor(allocator, opened, sensor, opened.label(), opened.detail());
}

const FrameSource = frame_source.FrameSource;

/// The FrameSource over `Input`: a host object with `picture(self, when)` and
/// `close(self)`.
pub fn Hosted(comptime Input: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        input: *Input,
        converted: converted.Converted,
        format_control: *const u8,
        test_pattern: ?*const u8 = null,

        pub fn open(a: std.mem.Allocator, i: *Input, fc: *const u8, l: []const u8, d: []const u8) !FrameSource {
            return openWith(a, i, fc, null, l, d);
        }

        pub fn openWithSensor(
            a: std.mem.Allocator,
            i: *Input,
            s: *const sccb.Sensor,
            l: []const u8,
            d: []const u8,
        ) !FrameSource {
            return openWith(a, i, &s.format, &s.test_pattern, l, d);
        }

        fn openWith(
            a: std.mem.Allocator,
            i: *Input,
            fc: *const u8,
            tp: ?*const u8,
            l: []const u8,
            d: []const u8,
        ) !FrameSource {
            const self = try a.create(Self);
            self.* = .{
                .allocator = a,
                .input = i,
                .converted = .{ .input = .{ .width = 0, .height = 0, .pixels = &.{} }, .format = .yuv422 },
                .format_control = fc,
                .test_pattern = tp,
            };
            return .{ .context = self, .vtable = &vtable, .label = l, .detail = d };
        }

        const vtable = FrameSource.VTable{ .frame = frame, .fill = fill, .close = close, .preview = preview };

        fn preview(context: *anyopaque) ?frame_source.Preview {
            const self: *Self = @ptrCast(@alignCast(context));
            if (colorBarsActive(self.test_pattern)) {
                return .{ .width = 8, .height = 1, .pixels = &color_bar_pixels };
            }
            return previewFrame(self.input.picture(0));
        }

        fn frame(context: *anyopaque, when: u64, shape: frame_source.Shape) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.converted.input = if (colorBarsActive(self.test_pattern))
                colorBarFrame()
            else
                frameOf(self.input.picture(when));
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

test "0x503D color-bar test pattern overrides host input in Hosted source" {
    var fake: Fake = .{};
    var sensor: sccb.Sensor = .{ .format = 0x6F, .test_pattern = sccb.test_mode.enable };
    const source = try Hosted(Fake).openWithSensor(std.testing.allocator, &fake, &sensor, "fake", "fake:0");
    defer source.close();

    // 8 pixels RGB565 = 16 bytes; first bar white (0xFFFF), last bar black (0x0000).
    source.frame(42, .{ .width = 16, .lines = 1 });
    try std.testing.expectEqual(@as(?u64, null), fake.asked);
    var line: [16]u8 = undefined;
    source.fill(0, 0, &line);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF }, line[0..2]);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00 }, line[14..16]);

    // Disabling 0x503D resumes host input.
    sensor.test_pattern = 0;
    source.frame(99, .{ .width = 4, .lines = 1 });
    try std.testing.expectEqual(@as(?u64, 99), fake.asked);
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
