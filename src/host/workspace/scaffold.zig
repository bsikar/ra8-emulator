//! Workspace root creation and idempotent standard directory scaffolding.
const std = @import("std");

const entry = @import("entry.zig");
const paths = @import("path.zig");

/// Standard subdirectories created inside every managed workspace.
const standard_dirs = [_][]const u8{ "src", "build", "boards" };

/// Creates `root_path` (including any missing ancestors) and opens it for iteration.
pub fn ensureRoot(io: std.Io, root_path: []const u8) !std.Io.Dir {
    if (root_path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, root_path, 0) != null) return error.InvalidPath;
    try std.Io.Dir.cwd().createDirPath(io, root_path);
    const dir = try std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.NotDir;
    return dir;
}

/// Ensures every standard workspace subdirectory exists without modifying existing files.
pub fn ensureStandardDirs(dir: std.Io.Dir, io: std.Io) !void {
    for (standard_dirs) |name| {
        try ensureDirectChild(dir, io, name);
    }
}

/// Ensures a workspace-relative directory path exists without following symlinks
/// or overwriting existing files.
fn ensureDir(root: std.Io.Dir, io: std.Io, rel_path: []const u8) !void {
    var buffer: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(rel_path, &buffer);
    if (normalized.len == 0) return;

    var current = try root.openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
    defer current.close(io);

    var parts = std.mem.splitScalar(u8, normalized, '/');
    while (parts.next()) |segment| {
        try ensureDirectChild(current, io, segment);
        const child = try current.openDir(io, segment, .{ .iterate = true, .follow_symlinks = false });
        const info = child.stat(io) catch |err| {
            child.close(io);
            return err;
        };
        if (info.kind != .directory) {
            child.close(io);
            return error.NotDir;
        }
        current.close(io);
        current = child;
    }
}

fn ensureDirectChild(dir: std.Io.Dir, io: std.Io, name: []const u8) !void {
    const existing = try entry.at(dir, io, name);
    if (existing.kind == .directory) return;
    if (existing.kind != .missing) return error.NotDir;
    dir.createDir(io, name, .default_dir) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        if ((try entry.at(dir, io, name)).kind != .directory) return error.NotDir;
    };
}

const scaffold = @This();

test "workspace scaffold creates root and standard directories idempotently without clobbering files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(std.testing.io, &base_buf);
    const root_path = try std.fs.path.join(std.testing.allocator, &.{ base_buf[0..base_len], "nested", "project" });
    defer std.testing.allocator.free(root_path);

    var dir = try scaffold.ensureRoot(std.testing.io, root_path);
    defer dir.close(std.testing.io);
    try scaffold.ensureStandardDirs(dir, std.testing.io);

    for (scaffold.standard_dirs) |name| {
        try std.testing.expectEqual(entry.Kind.directory, (try entry.at(dir, std.testing.io, name)).kind);
    }

    try dir.writeFile(std.testing.io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
    try dir.writeFile(std.testing.io, .{ .sub_path = "build/notes.txt", .data = "preserved" });

    // Re-running scaffolding must be idempotent and keep existing files intact.
    try scaffold.ensureStandardDirs(dir, std.testing.io);
    const kept_src = try dir.readFileAlloc(std.testing.io, "src/main.zig", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(kept_src);
    try std.testing.expectEqualStrings("pub fn main() void {}\n", kept_src);
    const kept_build = try dir.readFileAlloc(std.testing.io, "build/notes.txt", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(kept_build);
    try std.testing.expectEqualStrings("preserved", kept_build);
}

test "workspace scaffold refuses to overwrite regular files or traverse outside root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src", .data = "existing file" });
    try std.testing.expectError(error.NotDir, scaffold.ensureStandardDirs(tmp.dir, std.testing.io));
    const kept = try tmp.dir.readFileAlloc(std.testing.io, "src", std.testing.allocator, .limited(128));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("existing file", kept);

    try scaffold.ensureDir(tmp.dir, std.testing.io, "nested/sub/dir");
    try std.testing.expectEqual(entry.Kind.directory, (try entry.at(tmp.dir, std.testing.io, "nested")).kind);
    try std.testing.expectError(error.InvalidPath, scaffold.ensureDir(tmp.dir, std.testing.io, "../escape"));
}
