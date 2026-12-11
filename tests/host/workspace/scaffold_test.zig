const std = @import("std");

const workspace = @import("ra8").host.workspace;

const io = std.testing.io;

test "workspace scaffold creates root and standard directories idempotently without clobbering files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const root_path = try std.fs.path.join(std.testing.allocator, &.{ base_buf[0..base_len], "nested", "project" });
    defer std.testing.allocator.free(root_path);

    var dir = try workspace.scaffold.ensureRoot(io, root_path);
    defer dir.close(io);
    try workspace.scaffold.ensureStandardDirs(dir, io);

    for (workspace.scaffold.standard_dirs) |name| {
        try std.testing.expectEqual(workspace.entry.Kind.directory, (try workspace.entry.at(dir, io, name)).kind);
    }

    try dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub fn main() void {}\n" });
    try dir.writeFile(io, .{ .sub_path = "build/notes.txt", .data = "preserved" });

    // Re-running scaffolding must be idempotent and keep existing files intact.
    try workspace.scaffold.ensureStandardDirs(dir, io);
    const kept_src = try dir.readFileAlloc(io, "src/main.zig", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(kept_src);
    try std.testing.expectEqualStrings("pub fn main() void {}\n", kept_src);
    const kept_build = try dir.readFileAlloc(io, "build/notes.txt", std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(kept_build);
    try std.testing.expectEqualStrings("preserved", kept_build);
}

test "workspace scaffold refuses to overwrite regular files or traverse outside root" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "src", .data = "existing file" });
    try std.testing.expectError(error.NotDir, workspace.scaffold.ensureStandardDirs(tmp.dir, io));
    const kept = try tmp.dir.readFileAlloc(io, "src", std.testing.allocator, .limited(128));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("existing file", kept);

    try workspace.scaffold.ensureDir(tmp.dir, io, "nested/sub/dir");
    try std.testing.expectEqual(workspace.entry.Kind.directory, (try workspace.entry.at(tmp.dir, io, "nested")).kind);
    try std.testing.expectError(error.InvalidPath, workspace.scaffold.ensureDir(tmp.dir, io, "../escape"));
}
