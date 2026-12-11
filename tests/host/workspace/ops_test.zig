const std = @import("std");

const workspace = @import("ra8").host.workspace;

const io = std.testing.io;

test "workspace meta and readText report and reject binary files cleanly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "dir", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "note.txt", .data = "hello world\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "blob.bin", .data = "ELF\x00\x01\x02\x03" });

    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    const text_meta = try ws.meta("note.txt");
    try std.testing.expectEqual(workspace.entry.Kind.file, text_meta.kind);
    try std.testing.expectEqual(@as(u8, 0), text_meta.binary);
    try std.testing.expectEqual(@as(u64, 12), text_meta.size);

    const bin_meta = try ws.meta("blob.bin");
    try std.testing.expectEqual(workspace.entry.Kind.file, bin_meta.kind);
    try std.testing.expectEqual(@as(u8, 1), bin_meta.binary);

    const dir_meta = try ws.meta("dir");
    try std.testing.expectEqual(workspace.entry.Kind.directory, dir_meta.kind);
    try std.testing.expectEqual(@as(u8, 0), dir_meta.binary);
    try std.testing.expectEqual(workspace.entry.Kind.missing, (try ws.meta("nope")).kind);

    var buf: [64]u8 = undefined;
    const text_read = try ws.readText("note.txt", 6, buf[0..5], false);
    try std.testing.expect(!text_read.binary);
    try std.testing.expect(!text_read.eof);
    try std.testing.expectEqualStrings("world", text_read.bytes);

    const bin_report = try ws.readText("blob.bin", 0, &buf, false);
    try std.testing.expect(bin_report.binary);
    try std.testing.expect(bin_report.eof);
    try std.testing.expectEqual(@as(usize, 0), bin_report.bytes.len);

    try std.testing.expectError(error.BinaryFile, ws.readText("blob.bin", 0, &buf, true));
    try std.testing.expectError(error.NotFile, ws.readText("dir", 0, &buf, false));
    try std.testing.expectError(error.FileNotFound, ws.readText("missing.txt", 0, &buf, false));
}

test "workspace createEntry, moveEntry, and deleteEntry manage files and directories" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = io };

    try std.testing.expectError(error.FileNotFound, ws.createEntry("a/b/file.txt", .file, false));
    const created_file = try ws.createEntry("a/b/file.txt", .file, true);
    try std.testing.expectEqual(workspace.entry.Kind.file, created_file.kind);
    try std.testing.expectError(error.Conflict, ws.createEntry("a/b/file.txt", .file, true));

    const created_dir = try ws.createEntry("a/c", .directory, false);
    try std.testing.expectEqual(workspace.entry.Kind.directory, created_dir.kind);
    try std.testing.expectError(error.Conflict, ws.createEntry("a/c", .directory, false));
    const idem_dir = try ws.createEntry("a/c", .directory, true);
    try std.testing.expectEqual(workspace.entry.Kind.directory, idem_dir.kind);

    _ = try ws.write("a/b/file.txt", "payload", created_file);
    const moved = try ws.moveEntry("a/b/file.txt", "a/c/moved.txt", false);
    try std.testing.expectEqual(workspace.entry.Kind.file, moved.kind);
    try std.testing.expectEqual(workspace.entry.Kind.missing, (try ws.stat("a/b/file.txt")).kind);

    _ = try ws.createEntry("a/c/other.txt", .file, false);
    try std.testing.expectError(error.Conflict, ws.moveEntry("a/c/moved.txt", "a/c/other.txt", false));
    _ = try ws.moveEntry("a/c/moved.txt", "a/c/other.txt", true);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("payload", (try ws.read("a/c/other.txt", 0, &buf)).bytes);

    try std.testing.expectError(error.InvalidPath, ws.moveEntry("a", "a/sub", false));
    try std.testing.expectError(error.InvalidPath, ws.moveEntry("", "x", false));
    try std.testing.expectError(error.InvalidPath, ws.moveEntry("a/c/other.txt", ".", false));
    try std.testing.expectError(error.Conflict, ws.moveEntry("a/c/other.txt", "a/b", true));

    try std.testing.expectError(error.DirNotEmpty, ws.deleteEntry("a", false));
    try ws.deleteEntry("a/c/other.txt", false);
    try ws.deleteEntry("a/b", false);
    try ws.deleteEntry("a", true);
    try std.testing.expectEqual(workspace.entry.Kind.missing, (try ws.stat("a")).kind);
}

test "workspace rejects deleting or creating workspace root and all path escapes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "safe" });
    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = io };

    for ([_][]const u8{ "", ".", "./", "./." }) |root_alias| {
        try std.testing.expectError(error.InvalidPath, ws.deleteEntry(root_alias, false));
        try std.testing.expectError(error.InvalidPath, ws.deleteEntry(root_alias, true));
        try std.testing.expectError(error.InvalidPath, ws.createEntry(root_alias, .file, true));
        try std.testing.expectError(error.InvalidPath, ws.createEntry(root_alias, .directory, true));
    }

    var buf: [32]u8 = undefined;
    const bad_paths = [_][]const u8{
        "../outside",
        "sub/../../outside",
        "/etc/passwd",
        "\\Windows\\System32",
        "C:/escape.txt",
        "a\x00b",
        "trailing.",
        "trailing ",
    };
    for (bad_paths) |bad| {
        try std.testing.expectError(error.InvalidPath, ws.meta(bad));
        try std.testing.expectError(error.InvalidPath, ws.readText(bad, 0, &buf, false));
        try std.testing.expectError(error.InvalidPath, ws.createEntry(bad, .file, true));
        try std.testing.expectError(error.InvalidPath, ws.moveEntry(bad, "keep.txt", true));
        try std.testing.expectError(error.InvalidPath, ws.moveEntry("keep.txt", bad, true));
        try std.testing.expectError(error.InvalidPath, ws.deleteEntry(bad, true));
    }
    try std.testing.expectEqualStrings("safe", (try ws.read("keep.txt", 0, &buf)).bytes);
}

test "workspace file ops refuse symlink escapes and recursive delete never follows links" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside = std.testing.tmpDir(.{});
    defer outside.cleanup();
    try outside.dir.writeFile(io, .{ .sub_path = "sentinel.txt", .data = "outside-intact" });

    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_dir_path = out_buf[0..try outside.dir.realPath(io, &out_buf)];
    tmp.dir.symLink(io, out_dir_path, "dir_link", .{ .is_directory = true }) catch |err| {
        if (@import("builtin").os.tag == .windows and err == error.PermissionDenied) return error.SkipZigTest;
        return err;
    };
    var file_target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file_target = try std.fmt.bufPrint(&file_target_buf, "{s}/sentinel.txt", .{out_dir_path});
    try tmp.dir.symLink(io, file_target, "file_link", .{});

    try tmp.dir.createDir(io, "nested", .default_dir);
    try tmp.dir.symLink(io, out_dir_path, "nested/escape_dir", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "local.txt", .data = "local" });

    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = io };
    var buf: [64]u8 = undefined;

    try std.testing.expectEqual(workspace.entry.Kind.symlink, (try ws.meta("file_link")).kind);
    try std.testing.expectError(error.NotFile, ws.readText("file_link", 0, &buf, false));
    try std.testing.expectError(error.InvalidPath, ws.moveEntry("file_link", "copied.txt", false));
    try std.testing.expectError(error.InvalidPath, ws.moveEntry("local.txt", "file_link", true));

    try expectSymlinkRefused(ws.meta("dir_link/sentinel.txt"));
    try expectSymlinkRefused(ws.readText("dir_link/sentinel.txt", 0, &buf, false));
    try expectSymlinkRefused(ws.createEntry("dir_link/new.txt", .file, false));
    try expectSymlinkRefused(ws.createEntry("dir_link/sub/new.txt", .file, true));
    try expectSymlinkRefused(ws.moveEntry("local.txt", "dir_link/stolen.txt", true));
    try expectSymlinkRefused(ws.deleteEntry("dir_link/sentinel.txt", false));

    // Recursive delete unlinks the nested symlink without touching outside_dir.
    try ws.deleteEntry("nested", true);
    try std.testing.expectEqual(workspace.entry.Kind.missing, (try ws.stat("nested")).kind);

    const kept = try outside.dir.readFileAlloc(io, "sentinel.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("outside-intact", kept);
}

fn expectSymlinkRefused(result: anytype) !void {
    if (result) |_| return error.SymlinkEscaped else |err| switch (err) {
        error.NotDir, error.SymLinkLoop, error.AccessDenied, error.InvalidPath => {},
        else => return err,
    }
}
