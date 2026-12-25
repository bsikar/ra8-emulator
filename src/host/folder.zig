//! A host folder as the SD card builder reads it (components/sd_card/
//! mkimage.zig, RA8EMU-1020): its entries, its subfolders, and its files'
//! sizes and bytes. The builder never opens host files itself; the
//! application hands it a Folder.
const std = @import("std");

pub const Kind = enum { file, directory, other };
pub const Entry = struct { name: []const u8, kind: Kind };

pub const Folder = struct {
    io: std.Io,
    dir: std.Io.Dir,

    /// The folder at `path`, opened for listing.
    pub fn open(io: std.Io, path: []const u8) !Folder {
        return .{ .io = io, .dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) };
    }

    /// A folder over a directory the caller already opened for listing.
    pub fn of(io: std.Io, dir: std.Io.Dir) Folder {
        return .{ .io = io, .dir = dir };
    }

    pub fn close(self: *Folder) void {
        self.dir.close(self.io);
    }

    /// Every entry, in the host's order, names owned by `allocator`; free
    /// with `free`.
    pub fn list(self: Folder, allocator: std.mem.Allocator) ![]Entry {
        var entries: std.ArrayList(Entry) = .empty;
        errdefer {
            for (entries.items) |entry| {
                allocator.free(entry.name);
            }
            entries.deinit(allocator);
        }
        var it = self.dir.iterate();
        while (try it.next(self.io)) |entry| {
            const kind: Kind = switch (entry.kind) {
                .directory => .directory,
                .file => .file,
                else => .other,
            };
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            try entries.append(allocator, .{ .name = name, .kind = kind });
        }
        return entries.toOwnedSlice(allocator);
    }

    pub fn free(allocator: std.mem.Allocator, entries: []Entry) void {
        for (entries) |entry| {
            allocator.free(entry.name);
        }
        allocator.free(entries);
    }

    /// The subfolder `name`, which the caller closes.
    pub fn sub(self: Folder, name: []const u8) !Folder {
        return .{ .io = self.io, .dir = try self.dir.openDir(self.io, name, .{ .iterate = true }) };
    }

    pub fn size(self: Folder, name: []const u8) !u64 {
        return (try self.dir.statFile(self.io, name, .{})).size;
    }

    /// The whole file `name`, owned by `allocator`, at most 4 GiB - 1.
    pub fn read(self: Folder, allocator: std.mem.Allocator, name: []const u8) ![]u8 {
        return self.dir.readFileAlloc(self.io, name, allocator, .limited(std.math.maxInt(u32)));
    }
};

test "a folder lists files and subfolders, sizes and reads them" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hello" });
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "xy" });
    const folder = Folder.of(std.testing.io, tmp.dir);
    const entries = try folder.list(std.testing.allocator);
    defer Folder.free(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    var files: usize = 0;
    var dirs: usize = 0;
    for (entries) |entry| {
        switch (entry.kind) {
            .file => files += 1,
            .directory => dirs += 1,
            .other => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), files);
    try std.testing.expectEqual(@as(usize, 1), dirs);
    try std.testing.expectEqual(@as(u64, 5), try folder.size("a.txt"));
    var sub = try folder.sub("sub");
    defer sub.close();
    const bytes = try sub.read(std.testing.allocator, "b.txt");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("xy", bytes);
}

test "folder list cleans up without leaks or size mismatch on OOM at any step" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "one.txt", .data = "1" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "two.txt", .data = "2" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "three.txt", .data = "3" });
    const folder = Folder.of(std.testing.io, tmp.dir);
    for (0..6) |fail_at| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_at });
        if (folder.list(failing.allocator())) |items| {
            Folder.free(failing.allocator(), items);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
