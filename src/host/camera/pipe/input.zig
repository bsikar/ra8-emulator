//! Raw frames from a pipe for the camera (RA8EMU-584):
//! `--camera-source pipe:<path|->,<w>x<h>,<rgb24|yuyv|rgb565>`, read here in
//! ra8_host so the camera model never opens a handle (RA8EMU-1011).
//!
//! The pipe is read without blocking. Each capture drains what the writer
//! has sent so far, keeps the newest whole frame and shows it; a frame cut
//! short waits for the rest. Before the first frame arrives the capture is
//! black. A FIFO with no writer yet reads 0 bytes, so a 0-byte read only
//! counts as the writer closing once data has arrived; after that the last
//! frame is held and one line says so. The run never waits on the writer.
//! On Windows the emulator serves `\\.\pipe\NAME` itself (pipe_windows.zig,
//! RA8EMU-585).
const builtin = @import("builtin");
const std = @import("std");

const posix = std.posix;
const decoded = @import("../decoded_image.zig");
const host_read = @import("../../read.zig");
pub const pipe_windows = @import("windows.zig");
pub const raw = @import("frame.zig");

const win = pipe_windows;
const is_windows = builtin.os.tag == .windows;

/// The most whole frames one capture drains, so a writer faster than the
/// run (`cat /dev/zero`) cannot hold a capture forever.
pub const max_frames_per_capture: usize = 64;

pub const Pipe = struct {
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    owns_fd: bool,
    /// Windows only: `fd` is inherited standard input, peeked before reads.
    stdin: bool = false,
    arg: raw.Arg,
    /// The frame being received, and the newest whole one.
    pending: []u8,
    latest: []u8,
    filled: usize = 0,
    fresh: bool = false,
    seen_data: bool = false,
    closed: bool = false,
    /// Whole frames received over the run.
    frames: u64 = 0,
    image: decoded.Image,

    /// Open the named pipe, or standard input for "-", without blocking.
    pub fn load(allocator: std.mem.Allocator, io: std.Io, text: []const u8) !*Pipe {
        const arg = try raw.parseArg(text);
        const stdin = std.mem.eql(u8, arg.path, "-");
        if (is_windows) {
            const handle = if (stdin) host_read.stdin() else try win.serve(arg.path, arg.frameBytes());
            errdefer if (!stdin) host_read.close(handle);
            const self = try make(allocator, handle, !stdin, arg);
            self.stdin = stdin;
            return self;
        }
        _ = io;
        const fd = if (stdin) host_read.stdin() else try host_read.openFifo(arg.path);
        errdefer if (!stdin) host_read.close(fd);
        return fromFd(allocator, fd, !stdin, arg);
    }

    /// Read frames from `fd`, which is made non-blocking; closed at the end
    /// only when `owns_fd`.
    pub fn fromFd(allocator: std.mem.Allocator, fd: posix.fd_t, owns_fd: bool, arg: raw.Arg) !*Pipe {
        if (fd < 0) return error.FcntlFailed;
        if (!is_windows and owns_fd and !host_read.isFifo(fd)) return error.NotAFifo;
        const flags = while (true) {
            const got = std.c.fcntl(fd, std.c.F.GETFL);
            if (got >= 0) break got;
            if (posix.errno(@as(c_int, -1)) != .INTR) return error.FcntlFailed;
        };
        const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
        while (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) {
            if (posix.errno(@as(c_int, -1)) != .INTR) return error.FcntlFailed;
        }
        return make(allocator, fd, owns_fd, arg);
    }

    fn make(allocator: std.mem.Allocator, fd: posix.fd_t, owns_fd: bool, parsed: raw.Arg) !*Pipe {
        // The path outlives the caller's spec text (a served change parses
        // it from a short-lived buffer), so the pipe keeps its own copy.
        const path = try allocator.dupe(u8, parsed.path);
        errdefer allocator.free(path);
        var arg = parsed;
        arg.path = path;
        const image = try decoded.Image.alloc(allocator, arg.width, arg.height);
        errdefer image.deinit(allocator);
        const pending = try allocator.alloc(u8, arg.frameBytes());
        errdefer allocator.free(pending);
        const latest = try allocator.alloc(u8, arg.frameBytes());
        errdefer allocator.free(latest);
        const self = try allocator.create(Pipe);
        self.* = .{
            .allocator = allocator,
            .fd = fd,
            .owns_fd = owns_fd,
            .arg = arg,
            .pending = pending,
            .latest = latest,
            .image = image,
        };
        @memset(image.pixels, 0);
        return self;
    }

    /// Take whatever the writer has sent, never waiting for more.
    pub fn drain(self: *Pipe) void {
        var whole: usize = 0;
        while (!self.closed and whole < max_frames_per_capture) {
            const got = self.readNow() catch |err| switch (err) {
                error.WouldBlock => return,
                else => return self.hangUp(),
            };
            if (got == 0) return if (self.seen_data) self.hangUp();
            self.seen_data = true;
            self.filled += got;
            if (self.filled < self.pending.len) continue;
            std.mem.swap([]u8, &self.pending, &self.latest);
            self.filled = 0;
            self.fresh = true;
            self.frames +|= 1;
            whole += 1;
        }
    }

    fn readNow(self: *Pipe) !usize {
        const into = self.pending[self.filled..];
        if (is_windows) return win.readNow(self.fd, self.stdin, into);
        return posix.read(self.fd, into);
    }

    fn hangUp(self: *Pipe) void {
        self.closed = true;
        std.debug.print(
            "--camera-source pipe:{s}: the writer closed after {d} frames; holding the last one\n",
            .{ self.arg.path, self.frames },
        );
    }

    /// The newest whole frame at a capture: drain what the writer sent and
    /// show it, or keep showing the last one.
    pub fn picture(self: *Pipe, _: u64) decoded.Image {
        self.drain();
        if (self.fresh) raw.toRgb(self.arg.format, self.latest, self.image.pixels);
        self.fresh = false;
        return self.image;
    }

    pub fn close(self: *Pipe) void {
        const allocator = self.allocator;
        if (self.owns_fd) host_read.close(self.fd);
        allocator.free(self.arg.path);
        allocator.free(self.pending);
        allocator.free(self.latest);
        self.image.deinit(allocator);
        allocator.destroy(self);
    }
};

fn makeOsPipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    return fds;
}

fn writeAllFd(fd: posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (rc <= 0) return error.WriteFailed;
        off += @intCast(rc);
    }
}

test "camera pipe assembles partial frames, converts rgb24, and holds last frame after EOF" {
    if (is_windows) return error.SkipZigTest;
    const fds = try makeOsPipe();
    var writer_open = true;
    defer if (writer_open) {
        _ = std.c.close(fds[1]);
    };

    const arg = try raw.parseArg("pipe-test,2x1,rgb24");
    const cam = try Pipe.fromFd(std.testing.allocator, fds[0], true, arg);
    defer cam.close();

    // Before a whole frame arrives, picture stays black and non-blocking.
    try writeAllFd(fds[1], &.{ 0x11, 0x22, 0x33 });
    const black = cam.picture(0);
    try std.testing.expectEqual(@as(u64, 0), cam.frames);
    try std.testing.expectEqual(@as(u8, 0), black.pixels[0]);

    // Finish the first 2x1 RGB24 frame (6 bytes total).
    try writeAllFd(fds[1], &.{ 0x44, 0x55, 0x66 });
    const img = cam.picture(1);
    try std.testing.expectEqual(@as(u64, 1), cam.frames);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 }, img.pixels);

    // Closing the writer after data sets closed=true and preserves the last picture.
    _ = std.c.close(fds[1]);
    writer_open = false;
    const held = cam.picture(2);
    try std.testing.expect(cam.closed);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 }, held.pixels);
}

test "camera pipe caps per-capture drain burst and rejects invalid fd" {
    if (is_windows) return error.SkipZigTest;
    const arg = try raw.parseArg("burst,1x1,rgb24");
    try std.testing.expectError(error.FcntlFailed, Pipe.fromFd(std.testing.allocator, -1, false, arg));

    const fds = try makeOsPipe();
    defer _ = std.c.close(fds[1]);
    const cam = try Pipe.fromFd(std.testing.allocator, fds[0], true, arg);
    defer cam.close();

    var burst: [(max_frames_per_capture + 5) * 3]u8 = undefined;
    for (0..max_frames_per_capture + 5) |i| {
        burst[i * 3] = @intCast(i);
        burst[i * 3 + 1] = 0x10;
        burst[i * 3 + 2] = 0x20;
    }
    try writeAllFd(fds[1], &burst);
    cam.drain();
    try std.testing.expectEqual(@as(u64, max_frames_per_capture), cam.frames);
    cam.drain();
    try std.testing.expectEqual(@as(u64, max_frames_per_capture + 5), cam.frames);
}
