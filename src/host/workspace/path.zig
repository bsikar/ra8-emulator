//! Portable workspace-relative paths and no-follow directory traversal.
const std = @import("std");

pub const capacity = 4096;

pub fn normalize(path: []const u8, out: []u8) ![]const u8 {
    if (path.len > capacity) return error.NameTooLong;
    if (path.len != 0 and (path[0] == '/' or path[0] == '\\')) return error.InvalidPath;
    if (std.mem.indexOfAny(u8, path, ":\x00") != null) return error.InvalidPath;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var used: usize = 0;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        try appendPart(out, &used, part);
    }
    return out[0..used];
}

fn appendPart(out: []u8, used: *usize, part: []const u8) !void {
    if (std.mem.eql(u8, part, "..")) return error.InvalidPath;
    // Windows strips these suffixes; refuse aliases on every platform.
    if (part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.InvalidPath;
    const needed = part.len + @intFromBool(used.* != 0);
    if (needed > out.len - used.*) return error.NameTooLong;
    if (used.* != 0) {
        out[used.*] = '/';
        used.* += 1;
    }
    @memcpy(out[used.*..][0..part.len], part);
    used.* += part.len;
}

pub const Parent = struct {
    dir: std.Io.Dir,
    name: []const u8,

    pub fn close(self: Parent, io: std.Io) void {
        self.dir.close(io);
    }
};

/// Every ancestor is opened separately without following a link. `path` is normalized.
pub fn parent(root: std.Io.Dir, io: std.Io, path: []const u8) !Parent {
    var dir = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var name = parts.next().?;
    while (parts.next()) |next| {
        const child = try openChildDir(dir, io, name);
        dir.close(io);
        dir = child;
        name = next;
    }
    return .{ .dir = dir, .name = if (name.len == 0) "." else name };
}

/// Like `parent`, creating missing intermediate directories one component at a time
/// without ever following a symlink. `path` must be normalized and non-empty.
pub fn ensureParents(root: std.Io.Dir, io: std.Io, path: []const u8) !Parent {
    var dir = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var name = parts.next().?;
    while (parts.next()) |next| {
        const child = openOrCreateChildDir(dir, io, name) catch |err| return err;
        dir.close(io);
        dir = child;
        name = next;
    }
    return .{ .dir = dir, .name = if (name.len == 0) "." else name };
}

/// True when `candidate` is equal to `ancestor` or strictly beneath it. Both are normalized.
pub fn isSameOrAncestor(ancestor: []const u8, candidate: []const u8) bool {
    if (ancestor.len == 0) return true;
    if (std.mem.eql(u8, ancestor, candidate)) return true;
    if (candidate.len <= ancestor.len) return false;
    return std.mem.startsWith(u8, candidate, ancestor) and candidate[ancestor.len] == '/';
}

fn openChildDir(dir: std.Io.Dir, io: std.Io, name: []const u8) !std.Io.Dir {
    const child = try dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    const info = child.stat(io) catch |err| {
        child.close(io);
        return err;
    };
    if (info.kind != .directory) {
        child.close(io);
        return error.NotDir;
    }
    return child;
}

fn openOrCreateChildDir(dir: std.Io.Dir, io: std.Io, name: []const u8) !std.Io.Dir {
    return openChildDir(dir, io, name) catch |err| {
        if (err != error.FileNotFound) return err;
        try createChildDir(dir, io, name);
        return openChildDir(dir, io, name);
    };
}

fn createChildDir(dir: std.Io.Dir, io: std.Io, name: []const u8) !void {
    dir.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

const self_mod = @This();

test "workspace paths normalize native separators and refuse escapes and aliases" {
    var buffer: [self_mod.capacity]u8 = undefined;
    try std.testing.expectEqualStrings("src/main.zig", try self_mod.normalize("./src\\main.zig", &buffer));
    try std.testing.expectEqualStrings("", try self_mod.normalize(".", &buffer));
    for ([_][]const u8{
        "../outside",
        "src/../../outside",
        "/etc/passwd",
        "\\\\host\\share",
        "C:main.zig",
        "C:/main.zig",
        "file:stream",
        "a\x00b",
        "name.",
        "name ",
    }) |name| {
        try std.testing.expectError(error.InvalidPath, self_mod.normalize(name, &buffer));
    }
    var small: [2]u8 = undefined;
    try std.testing.expectError(error.NameTooLong, self_mod.normalize("src", &small));
}
