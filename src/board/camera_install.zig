//! Changing where the CEU's pixels come from on a running board
//! (RA8EMU-795): the application opens the new source first (RA8EMU-1011),
//! then this closes the old source and puts the new one where the CEU
//! reads. A source that cannot be opened never gets here, so the old one
//! stays in place.
const std = @import("std");

const Board = @import("board.zig").Board;
const camera_gradient = @import("ra8_chip").periph.ceu.camera.gradient;
const frame_source = @import("ra8_chip").periph.frame_source;

/// Install `next` as `board`'s camera source; the board owns it from here.
/// Call it only on the thread that steps the board.
pub fn install(board: *Board, next: frame_source.FrameSource) void {
    board.capture.source.close();
    board.capture.source = next;
}

const TestCameraStub = struct {
    closed: u32 = 0,

    fn frame(_: *anyopaque, _: u64, _: frame_source.Shape) void {}
    fn fill(_: *anyopaque, _: u32, _: u32, out: []u8) void {
        @memset(out, 0);
    }
    fn close(context: *anyopaque) void {
        const self: *TestCameraStub = @ptrCast(@alignCast(context));
        self.closed += 1;
    }
    const vtable: frame_source.FrameSource.VTable = .{ .frame = frame, .fill = fill, .close = close };

    fn source(self: *TestCameraStub, label: []const u8) frame_source.FrameSource {
        return .{ .context = self, .vtable = &vtable, .label = label };
    }
};

test "an opened source replaces the old one and closes it" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var old: TestCameraStub = .{};
    var next: TestCameraStub = .{};
    board.capture.source = old.source("old");
    install(&board, next.source("next"));
    try std.testing.expectEqual(@as(u32, 1), old.closed);
    try std.testing.expectEqual(@as(u32, 0), next.closed);
    try std.testing.expectEqualStrings("next", board.capture.source.label);
    board.capture.source = camera_gradient.source();
}

test "board deinit closes the active source exactly once" {
    var board = Board.init(std.testing.allocator);
    var stub: TestCameraStub = .{};
    board.capture.source = stub.source("stub");
    board.deinit();
    try std.testing.expectEqual(@as(u32, 1), stub.closed);
}
