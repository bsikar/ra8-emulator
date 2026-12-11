const builtin = @import("builtin");
const std = @import("std");

const shell = @import("ra8").host.shell;

test "host shell manager spawns interactive pty and streams command output on linux" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELL", "/bin/sh");

    var mgr = try shell.Manager.init(std.testing.allocator, null, &env);
    defer mgr.deinit();

    const id = try mgr.open(80, 24, "");
    try mgr.resize(id, 100, 30);
    try mgr.write(id, "echo PTY_MARKER_42; exit 0\n");

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var saw_marker = false;
    var saw_exit = false;
    var buf: [1024]u8 = undefined;
    var attempts: usize = 0;
    while (attempts < 400 and (!saw_marker or !saw_exit)) : (attempts += 1) {
        while (mgr.pollNext(&buf)) |ev| {
            switch (ev) {
                .data => |d| {
                    try out.appendSlice(std.testing.allocator, buf[0..d.len]);
                    if (std.mem.indexOf(u8, out.items, "PTY_MARKER_42") != null) saw_marker = true;
                },
                .exit => |x| {
                    try std.testing.expectEqual(id, x.id);
                    try std.testing.expectEqual(@as(i32, 0), x.code);
                    saw_exit = true;
                },
            }
        }
        if (!saw_marker or !saw_exit) std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch break;
    }
    try std.testing.expect(saw_marker);
    try std.testing.expect(saw_exit);
}
