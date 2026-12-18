//! A host folder of C6 network tapes (`--net-record`, `--net-replay`,
//! RA8EMU-560): the files behind the C6 model's tape Store (RA8EMU-1020).
const std = @import("std");

pub const Root = struct { io: std.Io, dir: std.Io.Dir };
pub const File = struct { io: std.Io, file: std.Io.File };

const heap = std.heap.page_allocator;

/// The tape folder at `path`, made first when `make` is set (recording).
pub fn open(io: std.Io, path: []const u8, make: bool) !*Root {
    const cwd = std.Io.Dir.cwd();
    if (make) try cwd.createDirPath(io, path);
    const root = try heap.create(Root);
    errdefer heap.destroy(root);
    root.* = .{ .io = io, .dir = try cwd.openDir(io, path, .{}) };
    return root;
}

pub fn release(root: *Root) void {
    root.dir.close(root.io);
    heap.destroy(root);
}

pub fn create(root: *Root, name: []const u8) !*File {
    const file = try heap.create(File);
    errdefer heap.destroy(file);
    file.* = .{ .io = root.io, .file = try root.dir.createFile(root.io, name, .{}) };
    return file;
}

pub fn append(file: *File, bytes: []const u8) !void {
    try file.file.writeStreamingAll(file.io, bytes);
}

pub fn close(file: *File) void {
    file.file.close(file.io);
    heap.destroy(file);
}

pub fn readAlloc(root: *Root, name: []const u8, allocator: std.mem.Allocator, max: usize) ![]u8 {
    return root.dir.readFileAlloc(root.io, name, allocator, .limited(max));
}

pub fn readInto(root: *Root, name: []const u8, out: []u8) ![]u8 {
    return root.dir.readFile(root.io, name, out);
}

const tape_dir = @This();

fn scratch(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    const len = try tmp.dir.realPath(std.testing.io, buf);
    return buf[0..len];
}

test "a tape written in pieces reads back whole and into a buffer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try scratch(&tmp, &buf);
    const root = try tape_dir.open(std.testing.io, path, true);
    defer tape_dir.release(root);
    const file = try tape_dir.create(root, "a.tape");
    try tape_dir.append(file, "ab");
    try tape_dir.append(file, "cd");
    tape_dir.close(file);

    const whole = try tape_dir.readAlloc(root, "a.tape", std.testing.allocator, 64);
    defer std.testing.allocator.free(whole);
    try std.testing.expectEqualStrings("abcd", whole);
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("abcd", try tape_dir.readInto(root, "a.tape", &out));
}

test "recording makes the folder, replay needs it to exist" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try scratch(&tmp, &buf);
    var joined: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&joined, "{s}/tapes", .{base});
    try std.testing.expectError(error.FileNotFound, tape_dir.open(std.testing.io, path, false));
    tape_dir.release(try tape_dir.open(std.testing.io, path, true));
    tape_dir.release(try tape_dir.open(std.testing.io, path, false));
}

test "a missing tape is an error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tape_dir.open(std.testing.io, try scratch(&tmp, &buf), false);
    defer tape_dir.release(root);
    try std.testing.expectError(error.FileNotFound, tape_dir.readAlloc(root, "none.tape", std.testing.allocator, 64));
}
