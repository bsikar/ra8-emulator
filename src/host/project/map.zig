//! Lexical source paths use the path's own grammar, independent of the host OS.
const std = @import("std");

pub fn normalize(name: []const u8, into: []u8) ![]const u8 {
    const floor = try writePrefix(name, into);
    var used = floor;
    var ends: [512]usize = undefined;
    var count: usize = 0;
    var parts = std.mem.tokenizeAny(u8, name[floor..], "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (count == 0) return error.SourceUnavailable;
            count -= 1;
            used = ends[count];
            continue;
        }
        try appendComponent(into, &used, floor, &ends, &count, part);
    }
    return into[0..used];
}

fn writePrefix(name: []const u8, into: []u8) !usize {
    if (name.len == 0 or name.len > 4096 or name.len > into.len) return error.SourceUnavailable;
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.SourceUnavailable;
    const drive = name.len >= 3 and std.ascii.isAlphabetic(name[0]) and name[1] == ':' and slash(name[2]);
    if (drive) {
        @memcpy(into[0..3], &[_]u8{ name[0], ':', '/' });
        return 3;
    }
    if (!slash(name[0])) return error.SourceUnavailable;
    const used: usize = if (name.len > 1 and slash(name[1])) 2 else 1;
    @memset(into[0..used], '/');
    return used;
}

fn appendComponent(
    into: []u8,
    used: *usize,
    floor: usize,
    ends: *[512]usize,
    count: *usize,
    part: []const u8,
) !void {
    if (count.* == ends.len) return error.SourceUnavailable;
    ends[count.*] = used.*;
    count.* += 1;
    if (used.* > floor) {
        into[used.*] = '/';
        used.* += 1;
    }
    @memcpy(into[used.*..][0..part.len], part);
    used.* += part.len;
}

pub fn prefix(name: []const u8, root: []const u8) bool {
    if (name.len < root.len) return false;
    const windows = (root.len > 1 and root[1] == ':') or std.mem.startsWith(u8, root, "//");
    if (!(if (windows)
        std.ascii.eqlIgnoreCase(name[0..root.len], root)
    else
        std.mem.eql(u8, name[0..root.len], root))) return false;
    return name.len == root.len or std.mem.endsWith(u8, root, "/") or name[root.len] == '/';
}

pub fn replace(name: []const u8, from: []const u8, to: []const u8, into: []u8) ![]const u8 {
    if (!prefix(name, from)) return error.SourceUnavailable;
    const joined = try std.fmt.bufPrint(
        into,
        "{s}/{s}",
        .{ std.mem.trimEnd(u8, to, "/"), std.mem.trimStart(u8, name[from.len..], "/") },
    );
    return std.mem.trimEnd(u8, joined, if (joined.len > 3) "/" else "");
}

fn slash(c: u8) bool {
    return c == '/' or c == '\\';
}

const map = @This();

test "source mapping uses lexical component boundaries across client and server platforms" {
    var buffer: [4096]u8 = undefined;
    try std.testing.expectEqualStrings(
        "C:/client/project/main.zig",
        try map.normalize(
            "C:\\client\\project\\src\\..\\main.zig",
            &buffer,
        ),
    );
    try std.testing.expect(map.prefix("c:/CLIENT/project/main.zig", "C:/client/project"));
    try std.testing.expect(!map.prefix("/server/project-two/main.zig", "/server/project"));
    try std.testing.expect(!map.prefix("/SERVER/project/main.zig", "/server/project"));
    try std.testing.expectEqualStrings(
        "/server/project/main.zig",
        try map.replace(
            "C:/client/project/main.zig",
            "C:/client/project",
            "/server/project",
            &buffer,
        ),
    );
    try std.testing.expectEqualStrings(
        "C:/client/project/main.zig",
        try map.replace(
            "/server/project/main.zig",
            "/server/project",
            "C:/client/project",
            &buffer,
        ),
    );
    try std.testing.expectError(error.SourceUnavailable, map.normalize("/../../escape.zig", &buffer));
    try std.testing.expectError(error.SourceUnavailable, map.normalize("relative/main.zig", &buffer));
}
