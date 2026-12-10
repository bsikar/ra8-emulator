//! Workspace root creation and idempotent standard directory scaffolding.
const std = @import("std");

const entry = @import("entry.zig");
const paths = @import("path.zig");

/// Standard subdirectories created inside every managed workspace.
pub const standard_dirs = [_][]const u8{ "src", "build", "boards" };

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
pub fn ensureDir(root: std.Io.Dir, io: std.Io, rel_path: []const u8) !void {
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
