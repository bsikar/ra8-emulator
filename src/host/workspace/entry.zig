//! Workspace metadata, independent of wire framing.
const std = @import("std");

pub const binary_sniff_bytes: usize = 8192;

pub const Kind = enum(u8) { missing, file, directory, symlink, other };
pub const Version = struct {
    kind: Kind = .missing,
    size: u64 = 0,
    modified_ns: i64 = 0,
    identity: u64 = 0,

    pub fn same(self: Version, other: Version) bool {
        return std.meta.eql(self, other);
    }
};
pub const Meta = struct {
    kind: Kind = .missing,
    binary: u8 = 0,
    size: u64 = 0,
    modified_ns: i64 = 0,
    identity: u64 = 0,

    pub fn fromVersion(ver: Version, is_binary: bool) Meta {
        return .{
            .kind = ver.kind,
            .binary = @intFromBool(is_binary),
            .size = ver.size,
            .modified_ns = ver.modified_ns,
            .identity = ver.identity,
        };
    }
};
pub const Entry = struct { name: []const u8, kind: Kind };

pub fn isBinaryBytes(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes, 0) != null;
}

pub fn sniffBinary(file: std.Io.File, io: std.Io, size: u64) !bool {
    const sample_len: usize = @intCast(@min(size, binary_sniff_bytes));
    if (sample_len == 0) return false;
    var buf: [binary_sniff_bytes]u8 = undefined;
    const got = try file.readPositionalAll(io, buf[0..sample_len], 0);
    return isBinaryBytes(buf[0..got]);
}

pub fn kind(value: std.Io.File.Kind) Kind {
    return switch (value) {
        .file => .file,
        .directory => .directory,
        .sym_link => .symlink,
        else => .other,
    };
}

pub fn version(stat: std.Io.File.Stat) !Version {
    return .{
        .kind = kind(stat.kind),
        .size = stat.size,
        .modified_ns = std.math.cast(i64, stat.mtime.nanoseconds) orelse return error.InvalidTimestamp,
        .identity = std.math.cast(u64, stat.inode) orelse return error.InvalidIdentity,
    };
}

pub fn at(dir: std.Io.Dir, io: std.Io, name: []const u8) !Version {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    return version(stat);
}

const entry = @This();

test "workspace versions distinguish missing files and identity changes" {
    const missing: entry.Version = .{};
    try std.testing.expect(missing.same(.{}));
    try std.testing.expect(!missing.same(.{ .kind = .file }));
    const before: entry.Version = .{ .kind = .file, .size = 4, .modified_ns = 5, .identity = 6 };
    try std.testing.expect(!before.same(.{ .kind = .file, .size = 4, .modified_ns = 5, .identity = 7 }));
    try std.testing.expectEqual(entry.Kind.symlink, entry.kind(.sym_link));
}
