//! Normalize Unix socket names before std.Io.net opens native Windows AFD.
const builtin = @import("builtin");
const std = @import("std");

/// Resolve the existing parent, leaving the not-yet-created socket alone.
/// POSIX retains its relative and abstract address semantics.
pub fn unix(io: std.Io, name: []const u8, buffer: []u8) ![]const u8 {
    if (builtin.os.tag != .windows or (name.len != 0 and name[0] == 0)) return name;
    const parent = std.fs.path.dirname(name) orelse ".";
    var canonical: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.cwd().realPathFile(io, parent, &canonical);
    return std.fmt.bufPrint(buffer, "{s}\\{s}", .{ canonical[0..len], std.fs.path.basename(name) });
}

const socket_path = @This();

test "Unix normalization resolves the parent without requiring a socket file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, ".zig-cache/tmp/{s}/absent.sock", .{tmp.sub_path});
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try socket_path.unix(std.testing.io, name, &buffer);
    if (builtin.os.tag == .windows) {
        try std.testing.expect(std.fs.path.isAbsolute(path));
        try std.testing.expectEqualStrings("absent.sock", std.fs.path.basename(path));
    } else try std.testing.expectEqualStrings(name, path);
}
