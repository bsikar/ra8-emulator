//! Changing where the camera engine's pixels come from on a running board
//! (RA8EMU-795, RA8EMU-1114). The caller opens the host input, since the
//! session never opens a host file or device. This wraps the input as the
//! camera's frame source, which reads the sensor's FORMAT CONTROL byte at
//! each capture, and installs it where the CEU reads.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const camera_install = @import("ra8_board").camera_install;
const FrameSource = @import("ra8_chip").periph.frame_source.FrameSource;
const hosted = @import("ra8_components").camera.hosted;
pub const Preview = @import("ra8_chip").periph.frame_source.Preview;
const test_ra8_board = @import("ra8_board");
const test_ra8_chip = @import("ra8_chip");
const test_ra8_components = @import("ra8_components");

/// Install `input` as `board`'s camera source: a host input the caller
/// opened, or null for the camera model's own gradient. The board owns the
/// input from here. On an error the input is closed and the old source
/// stays. Call it only on the thread that steps the board.
pub fn install(board: *Board, allocator: std.mem.Allocator, input: anytype) !void {
    set(board, try source(board, allocator, input));
}

/// The frame source for `input` (null: the gradient), not yet installed. It
/// owns `input`, closed on an error.
pub fn source(board: *Board, allocator: std.mem.Allocator, input: anytype) !FrameSource {
    return hosted.wrap(allocator, input, &board.wire.sensor.format);
}

/// Makes `next` the board's camera source and closes the old one. Cannot
/// fail, so a caller that built `next` in steps swaps only when all worked.
pub fn set(board: *Board, next: FrameSource) void {
    camera_install.install(board, next);
}

/// Read an RGB preview frame from the installed camera source, if available (RA8EMU-1180).
pub fn preview(board: *Board) ?Preview {
    return board.capture.source.preview();
}

const test_self = @This();

const test_Board = test_ra8_board.board.Board;
const board_camera = test_self;
const test_gradient = test_ra8_chip.periph.ceu.camera.gradient;

/// A host input that hands over one fixed pixel and counts its closes.
const Input = struct {
    closed: u32 = 0,
    pixel: [3]u8 = .{ 0x10, 0x20, 0x30 },

    pub fn picture(self: *Input, _: u64) test_ra8_components.camera.convert.Frame {
        return .{ .width = 1, .height = 1, .pixels = &self.pixel };
    }
    pub fn close(self: *Input) void {
        self.closed += 1;
    }
    pub fn label(_: *const Input) []const u8 {
        return "test input";
    }
    pub fn detail(_: *const Input) []const u8 {
        return "one pixel";
    }
};

test "an opened input becomes the camera source, and the next one closes it" {
    var board = test_Board.init(std.testing.allocator);
    defer board.deinit();
    var first: Input = .{};
    var second: Input = .{};
    try board_camera.install(&board, std.testing.allocator, @as(?*Input, &first));
    try std.testing.expectEqualStrings("test input", board.capture.source.label);
    try std.testing.expectEqualStrings("one pixel", board.capture.source.detail);
    try std.testing.expectEqual(@as(u32, 0), first.closed);

    try board_camera.install(&board, std.testing.allocator, @as(?*Input, &second));
    try std.testing.expectEqual(@as(u32, 1), first.closed);
    try std.testing.expectEqual(@as(u32, 0), second.closed);

    try board_camera.install(&board, std.testing.allocator, @as(?*Input, null));
    try std.testing.expectEqual(@as(u32, 1), second.closed);
    try std.testing.expectEqualStrings(test_gradient.source().label, board.capture.source.label);
}

test "no input is the gradient" {
    var board = test_Board.init(std.testing.allocator);
    defer board.deinit();
    try board_camera.install(&board, std.testing.allocator, @as(?*Input, null));
    try std.testing.expectEqualStrings(test_gradient.source().label, board.capture.source.label);
}
