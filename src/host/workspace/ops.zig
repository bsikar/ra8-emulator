//! Workspace-confined file and directory mutations plus binary-aware inspection.
const builtin = @import("builtin");
const std = @import("std");

const entry = @import("entry.zig");
const paths = @import("path.zig");
const saving = @import("save.zig");
const workspace = @import("workspace.zig");

pub const max_file_bytes: usize = 262_144;
pub const max_delete_depth: usize = 64;

pub const CreateKind = enum(u8) {
    file = 0,
    directory = 1,
};

pub const TextRead = struct {
    bytes: []const u8,
    version: entry.Version,
    eof: bool,
    binary: bool,
};

pub fn meta(root: std.Io.Dir, io: std.Io, name: []const u8) !entry.Meta {
    var buffer: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(name, &buffer);
    const parent = try paths.parent(root, io, normalized);
    defer parent.close(io);
    const ver = try entry.at(parent.dir, io, parent.name);
    if (ver.kind != .file) return entry.Meta.fromVersion(ver, false);
    const file = try parent.dir.openFile(
        io,
        parent.name,
        .{ .allow_directory = false, .follow_symlinks = false },
    );
    defer file.close(io);
    const live = try entry.version(try file.stat(io));
    if (live.kind != .file) return entry.Meta.fromVersion(live, false);
    const is_binary = try entry.sniffBinary(file, io, live.size);
    return entry.Meta.fromVersion(live, is_binary);
}

pub fn readText(
    root: std.Io.Dir,
    io: std.Io,
    name: []const u8,
    offset: u64,
    into: []u8,
    reject_binary: bool,
) !TextRead {
    if (into.len > max_file_bytes) return error.TooLarge;
    var buffer: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(name, &buffer);
    const parent = try paths.parent(root, io, normalized);
    defer parent.close(io);
    const kind = (try entry.at(parent.dir, io, parent.name)).kind;
    if (kind == .missing) return error.FileNotFound;
    if (kind != .file) return error.NotFile;
    const file = try parent.dir.openFile(
        io,
        parent.name,
        .{ .allow_directory = false, .follow_symlinks = false },
    );
    defer file.close(io);
    return readOpenedText(file, io, offset, into, reject_binary);
}

fn readOpenedText(
    file: std.Io.File,
    io: std.Io,
    offset: u64,
    into: []u8,
    reject_binary: bool,
) !TextRead {
    const before = try entry.version(try file.stat(io));
    if (before.kind != .file) return error.NotFile;
    if (offset > before.size) return error.BadOffset;
    if (try entry.sniffBinary(file, io, before.size)) {
        if (reject_binary) return error.BinaryFile;
        return .{ .bytes = "", .version = before, .eof = true, .binary = true };
    }
    const count: usize = @intCast(@min(before.size - offset, into.len));
    if (try file.readPositionalAll(io, into[0..count], offset) != count) return error.Conflict;
    if (!before.same(try entry.version(try file.stat(io)))) return error.Conflict;
    if (entry.isBinaryBytes(into[0..count])) {
        if (reject_binary) return error.BinaryFile;
        return .{ .bytes = "", .version = before, .eof = true, .binary = true };
    }
    return .{
        .bytes = into[0..count],
        .version = before,
        .eof = offset + count == before.size,
        .binary = false,
    };
}

pub fn createEntry(
    root: std.Io.Dir,
    io: std.Io,
    name: []const u8,
    kind: CreateKind,
    mkdir_p: bool,
) !entry.Version {
    var buffer: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(name, &buffer);
    if (normalized.len == 0) return error.InvalidPath;
    const parent = if (mkdir_p)
        try paths.ensureParents(root, io, normalized)
    else
        try paths.parent(root, io, normalized);
    defer parent.close(io);
    return switch (kind) {
        .file => createFileInParent(parent.dir, io, parent.name),
        .directory => createDirInParent(parent.dir, io, parent.name, mkdir_p),
    };
}

fn createFileInParent(dir: std.Io.Dir, io: std.Io, name: []const u8) !entry.Version {
    const existing = try entry.at(dir, io, name);
    if (existing.kind != .missing) return error.Conflict;
    return saving.save(dir, io, name, "", .{});
}

fn createDirInParent(dir: std.Io.Dir, io: std.Io, name: []const u8, mkdir_p: bool) !entry.Version {
    const existing = try entry.at(dir, io, name);
    if (existing.kind == .directory) {
        if (mkdir_p) return existing;
        return error.Conflict;
    }
    if (existing.kind != .missing) return error.Conflict;
    dir.createDir(io, name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => return error.Conflict,
        else => return err,
    };
    return entry.at(dir, io, name);
}

pub fn moveEntry(
    root: std.Io.Dir,
    io: std.Io,
    from_raw: []const u8,
    to_raw: []const u8,
    overwrite: bool,
) !entry.Version {
    var from_buf: [paths.capacity]u8 = undefined;
    var to_buf: [paths.capacity]u8 = undefined;
    const from = try paths.normalize(from_raw, &from_buf);
    const to = try paths.normalize(to_raw, &to_buf);
    if (from.len == 0 or to.len == 0) return error.InvalidPath;
    if (std.mem.eql(u8, from, to)) return validateSelfMove(root, io, from);
    if (paths.isSameOrAncestor(from, to)) return error.InvalidPath;

    const from_parent = try paths.parent(root, io, from);
    defer from_parent.close(io);
    const to_parent = try paths.parent(root, io, to);
    defer to_parent.close(io);

    try validateMoveTargets(from_parent, to_parent, io, overwrite);
    try from_parent.dir.rename(from_parent.name, to_parent.dir, to_parent.name, io);
    return entry.at(to_parent.dir, io, to_parent.name);
}

fn validateSelfMove(root: std.Io.Dir, io: std.Io, normalized: []const u8) !entry.Version {
    const parent = try paths.parent(root, io, normalized);
    defer parent.close(io);
    const ver = try entry.at(parent.dir, io, parent.name);
    if (ver.kind == .missing) return error.FileNotFound;
    if (ver.kind == .symlink) return error.InvalidPath;
    return ver;
}

fn validateMoveTargets(
    from_parent: paths.Parent,
    to_parent: paths.Parent,
    io: std.Io,
    overwrite: bool,
) !void {
    const src_ver = try entry.at(from_parent.dir, io, from_parent.name);
    if (src_ver.kind == .missing) return error.FileNotFound;
    if (src_ver.kind == .symlink) return error.InvalidPath;
    const dst_ver = try entry.at(to_parent.dir, io, to_parent.name);
    if (dst_ver.kind == .missing) return;
    if (!overwrite) return error.Conflict;
    if (dst_ver.kind == .symlink) return error.InvalidPath;
    if (dst_ver.kind != src_ver.kind) return error.Conflict;
}

pub fn deleteEntry(root: std.Io.Dir, io: std.Io, name: []const u8, recursive: bool) !void {
    var buffer: [paths.capacity]u8 = undefined;
    const normalized = try paths.normalize(name, &buffer);
    if (normalized.len == 0) return error.InvalidPath;
    const parent = try paths.parent(root, io, normalized);
    defer parent.close(io);
    const ver = try entry.at(parent.dir, io, parent.name);
    if (ver.kind == .missing) return error.FileNotFound;
    if (ver.kind != .directory) {
        try parent.dir.deleteFile(io, parent.name);
        return;
    }
    if (!recursive) {
        try parent.dir.deleteDir(io, parent.name);
        return;
    }
    try deleteTreeConfined(parent.dir, io, parent.name, 0);
}

const batch_slots: usize = 32;
const batch_name_bytes: usize = 8192;

const DeleteBatch = struct {
    names: [batch_slots][]const u8 = undefined,
    storage: [batch_name_bytes]u8 = undefined,
    count: usize = 0,
    used: usize = 0,

    fn fill(self: *DeleteBatch, dir: std.Io.Dir, io: std.Io) !void {
        self.count = 0;
        self.used = 0;
        var it = dir.iterate();
        while (try it.next(io)) |item| {
            if (self.count == batch_slots) break;
            if (item.name.len > self.storage.len - self.used) {
                if (self.count == 0) return error.NameTooLong;
                break;
            }
            @memcpy(self.storage[self.used..][0..item.name.len], item.name);
            self.names[self.count] = self.storage[self.used..][0..item.name.len];
            self.used += item.name.len;
            self.count += 1;
        }
    }
};

fn deleteTreeConfined(parent_dir: std.Io.Dir, io: std.Io, name: []const u8, depth: usize) anyerror!void {
    if (depth >= max_delete_depth) return error.TooLarge;
    var dir = try parent_dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    if ((try dir.stat(io)).kind != .directory) return error.NotDir;

    var batch: DeleteBatch = .{};
    while (true) {
        try batch.fill(dir, io);
        if (batch.count == 0) break;
        for (batch.names[0..batch.count]) |child_name| {
            try deleteChildConfined(dir, io, child_name, depth + 1);
        }
    }
    dir.close(io);
    try parent_dir.deleteDir(io, name);
}

fn deleteChildConfined(dir: std.Io.Dir, io: std.Io, child_name: []const u8, next_depth: usize) !void {
    const child_ver = try entry.at(dir, io, child_name);
    if (child_ver.kind == .missing) return;
    if (child_ver.kind == .directory) {
        try deleteTreeConfined(dir, io, child_name, next_depth);
        return;
    }
    try unlinkChild(dir, io, child_name, child_ver.kind == .symlink);
}

fn unlinkChild(dir: std.Io.Dir, io: std.Io, child_name: []const u8, is_symlink: bool) !void {
    // Unlinks files and symlinks directly without ever following a symlink target.
    dir.deleteFile(io, child_name) catch |err| {
        if (err == error.IsDir and is_symlink) {
            try dir.deleteDir(io, child_name);
            return;
        }
        return err;
    };
}

test "workspace meta and readText report and reject binary files cleanly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(std.testing.io, "dir", .default_dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "note.txt", .data = "hello world\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blob.bin", .data = "ELF\x00\x01\x02\x03" });

    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = std.testing.io };
    const text_meta = try ws.meta("note.txt");
    try std.testing.expectEqual(entry.Kind.file, text_meta.kind);
    try std.testing.expectEqual(@as(u8, 0), text_meta.binary);
    try std.testing.expectEqual(@as(u64, 12), text_meta.size);

    const bin_meta = try ws.meta("blob.bin");
    try std.testing.expectEqual(entry.Kind.file, bin_meta.kind);
    try std.testing.expectEqual(@as(u8, 1), bin_meta.binary);

    const dir_meta = try ws.meta("dir");
    try std.testing.expectEqual(entry.Kind.directory, dir_meta.kind);
    try std.testing.expectEqual(@as(u8, 0), dir_meta.binary);
    try std.testing.expectEqual(entry.Kind.missing, (try ws.meta("nope")).kind);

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
    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = std.testing.io };

    try std.testing.expectError(error.FileNotFound, ws.createEntry("a/b/file.txt", .file, false));
    const created_file = try ws.createEntry("a/b/file.txt", .file, true);
    try std.testing.expectEqual(entry.Kind.file, created_file.kind);
    try std.testing.expectError(error.Conflict, ws.createEntry("a/b/file.txt", .file, true));

    const created_dir = try ws.createEntry("a/c", .directory, false);
    try std.testing.expectEqual(entry.Kind.directory, created_dir.kind);
    try std.testing.expectError(error.Conflict, ws.createEntry("a/c", .directory, false));
    const idem_dir = try ws.createEntry("a/c", .directory, true);
    try std.testing.expectEqual(entry.Kind.directory, idem_dir.kind);

    _ = try ws.write("a/b/file.txt", "payload", created_file);
    const moved = try ws.moveEntry("a/b/file.txt", "a/c/moved.txt", false);
    try std.testing.expectEqual(entry.Kind.file, moved.kind);
    try std.testing.expectEqual(entry.Kind.missing, (try ws.stat("a/b/file.txt")).kind);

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
    try std.testing.expectEqual(entry.Kind.missing, (try ws.stat("a")).kind);
}

test "workspace rejects deleting or creating workspace root and all path escapes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "keep.txt", .data = "safe" });
    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = std.testing.io };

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
    try outside.dir.writeFile(std.testing.io, .{ .sub_path = "sentinel.txt", .data = "outside-intact" });

    var out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const out_dir_path = out_buf[0..try outside.dir.realPath(std.testing.io, &out_buf)];
    tmp.dir.symLink(std.testing.io, out_dir_path, "dir_link", .{ .is_directory = true }) catch |err| {
        if (builtin.os.tag == .windows and err == error.PermissionDenied) return error.SkipZigTest;
        return err;
    };
    var file_target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file_target = try std.fmt.bufPrint(&file_target_buf, "{s}/sentinel.txt", .{out_dir_path});
    try tmp.dir.symLink(std.testing.io, file_target, "file_link", .{});

    try tmp.dir.createDir(std.testing.io, "nested", .default_dir);
    try tmp.dir.symLink(std.testing.io, out_dir_path, "nested/escape_dir", .{ .is_directory = true });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "local.txt", .data = "local" });

    var ws: workspace.Workspace = .{ .dir = tmp.dir, .io = std.testing.io };
    var buf: [64]u8 = undefined;

    try std.testing.expectEqual(entry.Kind.symlink, (try ws.meta("file_link")).kind);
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
    try std.testing.expectEqual(entry.Kind.missing, (try ws.stat("nested")).kind);

    const kept = try outside.dir.readFileAlloc(std.testing.io, "sentinel.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("outside-intact", kept);
}

fn expectSymlinkRefused(result: anytype) !void {
    if (result) |_| return error.SymlinkEscaped else |err| switch (err) {
        error.NotDir, error.SymLinkLoop, error.AccessDenied, error.InvalidPath => {},
        else => return err,
    }
}
