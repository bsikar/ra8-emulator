//! Positional (`pread`/`pwrite`) host file backing for multi-GB sparse disk
//! images (RA8EMU-1607). Never loads the whole image into RAM.
const std = @import("std");

pub const Error = error{
    IoFailed,
    ReadOnly,
    OutOfRange,
};

/// Positional host file handle suitable for wrapping into `sd_card.disk_card.Backing`.
pub const PositionalDisk = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    size_bytes: u64,
    writable: bool,

    pub fn open(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        writable: bool,
    ) !*PositionalDisk {
        var file = try std.Io.Dir.cwd().openFile(
            io,
            path,
            .{ .mode = if (writable) .read_write else .read_only },
        );
        errdefer file.close(io);
        const st = try file.stat(io);
        if (st.kind != .file) return error.NotAFile;
        const self = try allocator.create(PositionalDisk);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .size_bytes = st.size,
            .writable = writable,
        };
        return self;
    }

    pub fn createSparse(
        allocator: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        total_bytes: u64,
    ) !*PositionalDisk {
        var file = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = true });
        errdefer file.close(io);
        try file.setLength(io, total_bytes);
        const self = try allocator.create(PositionalDisk);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .size_bytes = total_bytes,
            .writable = true,
        };
        return self;
    }

    pub fn sizeBytes(self: *const PositionalDisk) u64 {
        return self.size_bytes;
    }

    pub fn readAt(self: *PositionalDisk, offset: u64, out: []u8) Error!usize {
        if (offset > self.size_bytes) return Error.OutOfRange;
        return self.file.readPositionalAll(self.io, out, offset) catch return Error.IoFailed;
    }

    pub fn writeAt(self: *PositionalDisk, offset: u64, data: []const u8) Error!void {
        if (!self.writable) return Error.ReadOnly;
        const end = std.math.add(u64, offset, data.len) catch return Error.OutOfRange;
        if (end > self.size_bytes) return Error.OutOfRange;
        self.file.writePositionalAll(self.io, data, offset) catch return Error.IoFailed;
    }

    pub fn sync(self: *PositionalDisk) Error!void {
        if (!self.writable) return;
        self.file.sync(self.io) catch return Error.IoFailed;
    }

    pub fn close(self: *PositionalDisk) void {
        if (self.writable) {
            self.file.sync(self.io) catch |err| std.log.warn("sparse_disk sync failed: {s}", .{@errorName(err)});
        }
        self.file.close(self.io);
        self.allocator.destroy(self);
    }
};

test "PositionalDisk reads and writes sparse multi-GB files without full RAM allocation" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir_path);
    const img_path = try std.fmt.allocPrint(gpa, "{s}/sparse4g.img", .{dir_path});
    defer gpa.free(img_path);

    const four_gib: u64 = 4 * 1024 * 1024 * 1024;
    const disk = try PositionalDisk.createSparse(gpa, io, img_path, four_gib);
    defer disk.close();

    try std.testing.expectEqual(four_gib, disk.sizeBytes());
    const off: u64 = four_gib - 1024;
    const payload = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try disk.writeAt(off, &payload);
    try disk.sync();

    var read_back: [4]u8 = @splat(0);
    const got = try disk.readAt(off, &read_back);
    try std.testing.expectEqual(@as(usize, 4), got);
    try std.testing.expectEqualSlices(u8, &payload, &read_back);
}
