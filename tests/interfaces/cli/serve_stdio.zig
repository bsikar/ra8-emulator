//! Spawns `ra8_emulator serve --stdio` and drives it over its pipes
//! (RA8EMU-737): greet, load, run, pause, read registers, close stdin.
const std = @import("std");
const ra8 = @import("ra8");
const cli_app = @import("cli_app");
const test_paths = @import("test_paths");
const Stdio = ra8.rpc.stdio_transport.Stdio;
const serve_peer = @import("serve_peer.zig");
const image_path = serve_peer.image_path;

test "serve --stdio answers a client on its pipes and exits 0 once stdin closes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ test_paths.emulator, "serve", "--stdio", image_path },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    errdefer child.kill(io);
    var pipes: Stdio = .{ .input = child.stdout.?.handle, .output = child.stdin.?.handle };
    const peer = try serve_peer.Peer.init(gpa, pipes.transport());
    defer peer.deinit();
    try peer.drive();

    child.stdin.?.close(io);
    child.stdin = null;
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
}

test "serve without --stdio prints its usage and exits 2" {
    const result = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ test_paths.emulator, "serve", image_path },
    });
    defer std.testing.allocator.free(result.stdout);
    defer std.testing.allocator.free(result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    try std.testing.expectEqualStrings(cli_app.serve.main.usage, result.stderr);
    try std.testing.expectEqualStrings("", result.stdout);
}

test "CLI --help/-h/--version/-V and subcommand --help write to stdout and exit 0 (RA8EMU-1722, RA8EMU-1726, RA8EMU-1727)" {
    const cases = [_]struct { argv: []const []const u8, expect: []const u8 }{
        .{ .argv = &.{ test_paths.emulator, "--help" }, .expect = "usage: ra8_emulator" },
        .{ .argv = &.{ test_paths.emulator, "-h" }, .expect = "usage: ra8_emulator" },
        .{ .argv = &.{ test_paths.emulator, "--version" }, .expect = "ra8_emulator 0.1.0" },
        .{ .argv = &.{ test_paths.emulator, "-V" }, .expect = "ra8_emulator 0.1.0" },
        .{ .argv = &.{ test_paths.emulator, "serve", "--help" }, .expect = "usage: ra8_emulator serve" },
        .{ .argv = &.{ test_paths.emulator, "dap", "--help" }, .expect = "usage: ra8_emulator dap" },
        .{ .argv = &.{ test_paths.emulator, "--web", "--help" }, .expect = "Usage: ra8_emulator --web" },
        .{ .argv = &.{ test_paths.emulator, "history", "--help" }, .expect = "usage: ra8_emulator history" },
    };
    for (cases) |c| {
        const res = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = c.argv });
        defer std.testing.allocator.free(res.stdout);
        defer std.testing.allocator.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try std.testing.expect(std.mem.indexOf(u8, res.stdout, c.expect) != null);
        try std.testing.expectEqualStrings("", res.stderr);
    }

    const web_res = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ test_paths.emulator, "serve", "--web" },
    });
    defer std.testing.allocator.free(web_res.stdout);
    defer std.testing.allocator.free(web_res.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, web_res.term);
    try std.testing.expect(std.mem.indexOf(u8, web_res.stderr, "separate mode") != null);
}
