//! Verify installed compiler trees from a SHA-256-pinned archive manifest.
const builtin = @import("builtin");
const std = @import("std");

const digest = @import("digest.zig");
const ownership = @import("ownership.zig");
const tree_mod = @import("tree.zig");

const maximum_bytes: usize = 16_000_000;

const Parsed = struct {
    entry: tree_mod.Entry,
    wanted: *const [64]u8,
};

pub fn read(gpa: std.mem.Allocator, io: std.Io, record: std.Io.File) ![]u8 {
    const size = (try record.stat(io)).size;
    if (size > maximum_bytes) return error.ManifestLimit;
    const bytes = try gpa.alloc(u8, @intCast(size));
    errdefer gpa.free(bytes);
    if (try record.readPositionalAll(io, bytes, 0) != size) return error.CacheManifestMismatch;
    if ((try record.stat(io)).size != size) return error.CacheManifestMismatch;
    return bytes;
}

pub fn verify(bytes: []const u8, expected_sha256: []const u8, tree: *tree_mod.Tree) !void {
    if (bytes.len > maximum_bytes) return error.ManifestLimit;
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') return error.CacheManifestMismatch;
    if (!std.mem.eql(u8, &digest.bytes(bytes), expected_sha256)) return error.CacheManifestMismatch;
    var lines = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], '\n');
    while (lines.next()) |line| {
        const parsed = try parseLine(line);
        try tree.verifyRecorded(parsed.entry, parsed.wanted);
    }
    try tree.finish();
}

fn nextField(rest: *[]const u8) ![]const u8 {
    const space = std.mem.indexOfScalar(u8, rest.*, ' ') orelse return error.CacheManifestMismatch;
    if (space == 0) return error.CacheManifestMismatch;
    const field = rest.*[0..space];
    rest.* = rest.*[space + 1 ..];
    return field;
}

fn classifyHash(hash: *const [64]u8) !tree_mod.Kind {
    if (std.mem.allEqual(u8, hash, '-')) return .directory;
    for (hash) |c| {
        const is_hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (!is_hex) return error.CacheManifestMismatch;
    }
    return .file;
}

fn parseLine(line: []const u8) !Parsed {
    var rest = line;
    const mode_text = try nextField(&rest);
    const size_text = try nextField(&rest);
    const hash_text = try nextField(&rest);
    if (rest.len == 0 or hash_text.len != 64) return error.CacheManifestMismatch;
    const mode = std.fmt.parseInt(u32, mode_text, 8) catch return error.CacheManifestMismatch;
    if (mode > 0o777) return error.CacheManifestMismatch;
    const size = std.fmt.parseInt(u64, size_text, 10) catch return error.CacheManifestMismatch;
    const wanted = hash_text[0..64];
    const kind = try classifyHash(wanted);
    return .{
        .entry = .{ .name = rest, .kind = kind, .size = size, .mode = mode },
        .wanted = wanted,
    };
}

const Tree = tree_mod.Tree;
const manifest = @This();

const Source = struct {
    bytes: []const u8,

    pub fn writeTo(self: Source, writer: *std.Io.Writer) !void {
        try writer.writeAll(self.bytes);
    }
};

fn buildTree(io: std.Io, root: std.Io.Dir) ![]u8 {
    var tree = Tree.init(std.testing.allocator, io, root, true, "zig-test");
    defer tree.deinit();
    try tree.accept(.{
        .name = "zig-test/lib/std/std.zig",
        .kind = .file,
        .size = 18,
        .mode = 0o644,
    }, Source{ .bytes = "pub const x = 42;\n" });
    try tree.accept(.{
        .name = "zig-test/zig",
        .kind = .file,
        .size = 8,
        .mode = 0o755,
    }, Source{ .bytes = "compiler" });
    try tree.finish();
    return try std.testing.allocator.dupe(u8, tree.manifest.items);
}

test "pinned manifest verification checks installed bytes permissions extras and manifest hash" {
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    try ownership.makePrivate(io, temp.dir);
    const bytes = try buildTree(io, temp.dir);
    defer std.testing.allocator.free(bytes);
    const expected = digest.bytes(bytes);

    var ok = Tree.init(std.testing.allocator, io, temp.dir, false, "zig-test");
    defer ok.deinit();
    try manifest.verify(bytes, &expected, &ok);
    try std.testing.expectEqual(@as(u32, 2), ok.entries);
    try std.testing.expectEqual(@as(u64, 26), ok.bytes);

    var bad_hash = expected;
    bad_hash[0] = if (bad_hash[0] == 'a') 'b' else 'a';
    var wrong_digest = Tree.init(std.testing.allocator, io, temp.dir, false, "zig-test");
    defer wrong_digest.deinit();
    try std.testing.expectError(
        error.CacheManifestMismatch,
        manifest.verify(bytes, &bad_hash, &wrong_digest),
    );

    const malformed_line =
        "999 8 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa zig-test/zig\n";
    const malformed_sha = digest.bytes(malformed_line);
    var malformed = Tree.init(std.testing.allocator, io, temp.dir, false, "zig-test");
    defer malformed.deinit();
    try std.testing.expectError(
        error.CacheManifestMismatch,
        manifest.verify(malformed_line, &malformed_sha, &malformed),
    );

    try temp.dir.writeFile(io, .{ .sub_path = "zig-test/extra", .data = "injected" });
    var extra = Tree.init(std.testing.allocator, io, temp.dir, false, "zig-test");
    defer extra.deinit();
    try std.testing.expectError(
        error.ExtraCacheEntry,
        manifest.verify(bytes, &expected, &extra),
    );
    try temp.dir.deleteFile(io, "zig-test/extra");

    try makeMutable(temp.dir, "zig-test/lib/std/std.zig");
    try temp.dir.writeFile(io, .{ .sub_path = "zig-test/lib/std/std.zig", .data = "pub const x = 43;\n" });
    var tampered = Tree.init(std.testing.allocator, io, temp.dir, false, "zig-test");
    defer tampered.deinit();
    try std.testing.expectError(
        error.CacheIntegrityMismatch,
        manifest.verify(bytes, &expected, &tampered),
    );
}

fn makeMutable(dir: std.Io.Dir, name: []const u8) !void {
    const io = std.testing.io;
    if (builtin.os.tag != .windows) {
        try dir.setFilePermissions(io, name, .fromMode(0o644), .{ .follow_symlinks = false });
        return;
    }
    var buffer: [4096]u8 = undefined;
    const length = try dir.realPathFile(io, name, &buffer);
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(std.testing.allocator, buffer[0..length]);
    defer std.testing.allocator.free(wide);
    try std.testing.expect(SetFileAttributesW(wide.ptr, 0x80).toBool());
}

extern "kernel32" fn SetFileAttributesW([*:0]const u16, u32) callconv(.winapi) std.os.windows.BOOL;
