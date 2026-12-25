const std = @import("std");

const demo_board = @import("demo_board");
const ra8 = @import("ra8");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var reg = try ra8.board.BoardRegistry.fromSlice(&.{&demo_board.DemoBoard.part});
    const elf = demo_board.minimalArmElf();
    var opened = try ra8.session.openWithRegistry(allocator, io, .{ .elf_bytes = &elf }, &reg, "demo-sensor-board");
    defer opened.deinit();

    try opened.board().tick(opened.guest(), 64);

    const info = ra8.session.custom_part.sessionInfo(opened.board());
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ra8.session.custom_part.writeSessionInfoJson(&info, &out.writer);
    try out.writer.writeByte('\n');
    try std.Io.File.stdout().writeStreamingAll(io, out.written());
}
