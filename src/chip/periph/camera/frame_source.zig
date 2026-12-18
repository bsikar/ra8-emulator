//! Where the CEU's captured pixels come from (RA8EMU-505).
//!
//! The CEU used to paint one fixed gradient. A source behind this interface
//! can be swapped in instead: a still image, a video paced to emulated time,
//! a raw pipe, a host webcam. The CEU asks for one frame per armed capture,
//! at the emulated time of the arm, then pulls each destination line out of
//! it in chunks. A source answers in the bytes the firmware's buffer gets,
//! already in the format and size the firmware programmed, so the CEU never
//! knows which source it has.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// The frame the CEU is about to write: bytes per line and how many lines.
pub const Shape = struct {
    width: u32,
    lines: u32,
};

/// An RGB preview frame from the source for GUI observation (RA8EMU-1180).
pub const Preview = struct {
    width: u32,
    height: u32,
    pixels: []const u8,
};

pub const FrameSource = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// What the end-of-run report calls this source (RA8EMU-538).
    label: []const u8 = "synthetic gradient",
    /// The argument it was opened with, such as an image path; "" for none.
    detail: []const u8 = "",

    pub const VTable = struct {
        /// Ready the frame for one capture armed at `when` (emulated ns).
        frame: *const fn (context: *anyopaque, when: u64, shape: Shape) void,
        /// Fill `out` with line `row`'s bytes starting at byte `column`.
        fill: *const fn (context: *anyopaque, row: u32, column: u32, out: []u8) void,
        /// Let go of whatever the source holds open.
        close: *const fn (context: *anyopaque) void,
        /// Sample an RGB preview frame without altering the capture sequence.
        preview: ?*const fn (context: *anyopaque) ?Preview = null,
    };

    pub fn frame(self: FrameSource, when: u64, shape: Shape) void {
        self.vtable.frame(self.context, when, shape);
    }

    pub fn fill(self: FrameSource, row: u32, column: u32, out: []u8) void {
        self.vtable.fill(self.context, row, column, out);
    }

    pub fn close(self: FrameSource) void {
        self.vtable.close(self.context);
    }

    pub fn preview(self: FrameSource) ?Preview {
        const prev = self.vtable.preview orelse return null;
        return prev(self.context);
    }
};

const frame_source = chip_root.periph.ceu.camera.frame_source;

const Spy = struct {
    frames: u32 = 0,
    when: u64 = 0,
    shape: frame_source.Shape = .{ .width = 0, .lines = 0 },
    fills: u32 = 0,
    closed: bool = false,

    fn source(self: *Spy) frame_source.FrameSource {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = frame_source.FrameSource.VTable{ .frame = frame, .fill = fill, .close = close };

    fn frame(context: *anyopaque, when: u64, shape: frame_source.Shape) void {
        const self: *Spy = @ptrCast(@alignCast(context));
        self.frames += 1;
        self.when = when;
        self.shape = shape;
    }

    fn fill(context: *anyopaque, row: u32, column: u32, out: []u8) void {
        const self: *Spy = @ptrCast(@alignCast(context));
        self.fills += 1;
        @memset(out, @truncate(row * 16 + column));
    }

    fn close(context: *anyopaque) void {
        const self: *Spy = @ptrCast(@alignCast(context));
        self.closed = true;
    }
};

test "the interface forwards frame, fill and close to the source behind it" {
    var spy = Spy{};
    const source = spy.source();
    source.frame(1234, .{ .width = 8, .lines = 2 });
    try std.testing.expectEqual(@as(u32, 1), spy.frames);
    try std.testing.expectEqual(@as(u64, 1234), spy.when);
    try std.testing.expectEqual(@as(u32, 8), spy.shape.width);
    try std.testing.expectEqual(@as(u32, 2), spy.shape.lines);

    var line: [4]u8 = undefined;
    source.fill(1, 2, &line);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 18, 18, 18, 18 }, &line);
    try std.testing.expectEqual(@as(u32, 1), spy.fills);

    source.close();
    try std.testing.expect(spy.closed);
}
