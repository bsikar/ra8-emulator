//! An open V4L2 node on the host (RA8EMU-506): the file descriptor behind
//! the negotiation's ioctl seam, plus read() capture and release.
//!
//! Only Linux has V4L2. On other hosts `open` refuses with Unsupported and
//! nothing touches the system; the macOS and Windows webcams have their
//! own tickets (RA8EMU-502, RA8EMU-501).
const builtin = @import("builtin");
const std = @import("std");

const negotiate = @import("negotiate.zig");
const stream = @import("stream.zig");

/// True on hosts where a V4L2 device can be opened.
pub const supported = builtin.os.tag == .linux;

/// The errno an ioctl reports on a host without V4L2 (ENOSYS).
const no_system_call: u16 = 38;

pub const OpenError = error{ Unsupported, OpenFailed };
pub const ReadError = error{ ReadFailed, ShortFrame };

pub const Fd = struct {
    fd: std.posix.fd_t,

    /// Opens `path` for capture. Callers pass the consent gate first.
    pub fn open(path: []const u8) OpenError!Fd {
        if (comptime !supported) return error.Unsupported;
        const z = std.posix.toPosixPath(path) catch return error.OpenFailed;
        const flags: std.posix.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true };
        while (true) {
            const rc = std.posix.system.open(&z, flags, @as(std.posix.mode_t, 0));
            switch (std.posix.errno(rc)) {
                .SUCCESS => return .{ .fd = @intCast(rc) },
                .INTR => continue,
                else => return error.OpenFailed,
            }
        }
    }

    /// The ioctl seam the negotiation drives.
    pub fn device(self: *Fd) negotiate.Device {
        return .{ .ctx = self, .ioctlFn = ioctl };
    }

    fn ioctl(ctx: *anyopaque, request: u32, arg: *anyopaque) u16 {
        if (comptime !supported) return no_system_call;
        const self: *Fd = @ptrCast(@alignCast(ctx));
        const rc = std.os.linux.ioctl(self.fd, request, @intFromPtr(arg));
        return @backingInt(std.os.linux.errno(rc));
    }

    /// Reads one whole frame of `out.len` bytes with read() I/O.
    pub fn readFrame(self: *Fd, out: []u8) ReadError!void {
        const got = std.posix.read(self.fd, out) catch return error.ReadFailed;
        if (got != out.len) return error.ShortFrame;
    }

    /// The mapping seam a memory-mapped stream maps driver buffers with.
    pub fn mapper(self: *Fd) stream.Mapper {
        return .{ .ctx = self, .mapFn = map, .unmapFn = unmap };
    }

    fn map(ctx: *anyopaque, offset: u32, length: u32) ?[]u8 {
        if (comptime !supported) return null;
        if (length == 0) return null;
        const self: *Fd = @ptrCast(@alignCast(ctx));
        const prot: std.posix.PROT = .{ .READ = true, .WRITE = true };
        return std.posix.mmap(null, length, prot, .{ .TYPE = .SHARED }, self.fd, offset) catch null;
    }

    fn unmap(ctx: *anyopaque, memory: []u8) void {
        _ = ctx;
        if (comptime !supported) return;
        std.posix.munmap(@alignCast(memory));
    }

    /// Releases the device.
    pub fn close(self: *Fd) void {
        if (self.fd < 0) return;
        _ = std.posix.system.close(self.fd);
        self.fd = -1;
    }
};

const v4l2 = @This();

test "a missing node is refused" {
    if (!v4l2.supported) return error.SkipZigTest;
    try std.testing.expectError(error.OpenFailed, v4l2.Fd.open("/nonexistent/ra8-video9"));
}

test "a node that is not V4L2 fails QUERYCAP, so negotiation refuses it" {
    if (!v4l2.supported) return error.SkipZigTest;
    var fd = try v4l2.Fd.open("/dev/null");
    defer fd.close();
    try std.testing.expectError(error.QueryFailed, negotiate.negotiate(fd.device(), 320, 240));
}

test "read capture fills a whole frame, and a short read is reported" {
    if (!v4l2.supported) return error.SkipZigTest;
    var zero = try v4l2.Fd.open("/dev/zero");
    defer zero.close();
    var frame = @as([64]u8, @splat(0xAA));
    try zero.readFrame(&frame);
    try std.testing.expectEqualSlices(u8, &(@as([64]u8, @splat(0))), &frame);
    var empty = try v4l2.Fd.open("/dev/null");
    defer empty.close();
    try std.testing.expectError(error.ShortFrame, empty.readFrame(&frame));
}

test "hosts without V4L2 refuse to open anything" {
    if (v4l2.supported) return error.SkipZigTest;
    try std.testing.expectError(error.Unsupported, v4l2.Fd.open("/dev/video0"));
}

test "the mapper maps a page of a real file and unmaps it" {
    if (!v4l2.supported) return error.SkipZigTest;
    var zero = try v4l2.Fd.open("/dev/zero");
    defer zero.close();
    const mapper = zero.mapper();
    const memory = mapper.mapFn(mapper.ctx, 0, 4096) orelse return error.MapFailed;
    try std.testing.expectEqual(@as(usize, 4096), memory.len);
    try std.testing.expectEqual(@as(u8, 0), memory[4095]);
    mapper.unmapFn(mapper.ctx, memory);
    var empty = try v4l2.Fd.open("/dev/null");
    defer empty.close();
    const refused = empty.mapper();
    try std.testing.expect(refused.mapFn(refused.ctx, 0, 4096) == null);
    try std.testing.expect(refused.mapFn(refused.ctx, 0, 0) == null);
    empty.close();
    empty.close();
}
