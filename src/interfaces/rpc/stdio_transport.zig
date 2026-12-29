//! The RPC byte transport over stdin/stdout (RA8EMU-194). Windows reads and
//! writes the pipes through Win32 (RA8EMU-827); the link is always a pipe pair,
//! so readiness there is PeekNamedPipe's byte count.
const builtin = @import("builtin");
const std = @import("std");

const rpc = @import("ra8_rpc_wire");
const win32 = @import("ra8_host").win32;

const on_windows = builtin.os.tag == .windows;
pub const Handle = std.posix.fd_t;

pub const Stdio = struct {
    input: Handle = if (on_windows) win32.invalid_handle else 0,
    output: Handle = if (on_windows) win32.invalid_handle else 1,

    /// This process's own stdin and stdout.
    pub fn process() Stdio {
        if (!on_windows) return .{};
        return .{ .input = win32.stdHandle(win32.std_input), .output = win32.stdHandle(win32.std_output) };
    }
    pub fn transport(self: *Stdio) rpc.Transport {
        return .{ .ctx = self, .vtable = &vtable };
    }
    const vtable: rpc.Transport.VTable = .{ .send = send, .receive = receive, .poll = poll };
    const arm = if (on_windows) Windows else Posix;
    fn from(ctx: *anyopaque) *Stdio {
        return @ptrCast(@alignCast(ctx));
    }
    const max_write_stalls: usize = 64;

    fn send(ctx: *anyopaque, bytes: []const u8) rpc.Transport.Error!void {
        const self = from(ctx);
        var at: usize = 0;
        var stalls: usize = 0;
        while (at < bytes.len) {
            const n = try arm.write(self.output, bytes[at..]);
            if (n > 0) {
                at += n;
                stalls = 0;
                continue;
            }
            stalls += 1;
            if (stalls >= max_write_stalls) return error.LinkDown;
            try arm.waitWritable(self.output);
        }
    }
    fn receive(ctx: *anyopaque, into: []u8) rpc.Transport.Error!usize {
        if (into.len == 0) return 0;
        const self = from(ctx);
        if (!try arm.ready(self.input)) return 0;
        return arm.read(self.input, into);
    }
    fn poll(ctx: *anyopaque) usize {
        const self = from(ctx);
        const ready = arm.ready(self.input) catch true;
        return @intFromBool(ready);
    }
};

const Posix = struct {
    const posix = std.posix;
    fn write(fd: Handle, bytes: []const u8) rpc.Transport.Error!usize {
        const rc = posix.system.write(fd, bytes.ptr, bytes.len);
        return switch (posix.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .INTR, .AGAIN => 0,
            else => error.LinkDown,
        };
    }
    fn waitWritable(fd: Handle) rpc.Transport.Error!void {
        if (fd < 0) return error.LinkDown;
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        _ = posix.poll(&fds, 5) catch return error.LinkDown;
        if (fds[0].revents & (posix.POLL.ERR | posix.POLL.HUP | posix.POLL.NVAL) != 0 and
            fds[0].revents & posix.POLL.OUT == 0) return error.LinkDown;
    }
    /// True when a read will not block: bytes are waiting, peer hung up, or descriptor errored.
    fn ready(fd: Handle) rpc.Transport.Error!bool {
        if (fd < 0) return error.LinkDown;
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        _ = posix.poll(&fds, 0) catch return error.LinkDown;
        return fds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0;
    }
    fn read(fd: Handle, into: []u8) rpc.Transport.Error!usize {
        const rc = posix.system.read(fd, into.ptr, into.len);
        return switch (posix.errno(rc)) {
            .SUCCESS => if (rc == 0) error.LinkDown else @intCast(rc),
            .INTR, .AGAIN => 0,
            else => error.LinkDown,
        };
    }
};

const Windows = struct {
    fn waitWritable(_: Handle) rpc.Transport.Error!void {
        return error.LinkDown;
    }
    fn write(pipe: Handle, bytes: []const u8) rpc.Transport.Error!usize {
        const len: win32.DWORD = @intCast(@min(bytes.len, std.math.maxInt(win32.DWORD)));
        var written: win32.DWORD = 0;
        if (!win32.WriteFile(pipe, bytes.ptr, len, &written, null).toBool() or written == 0) return error.LinkDown;
        return written;
    }
    /// A broken pipe reads as ready so the read reports the hang-up.
    fn ready(pipe: Handle) rpc.Transport.Error!bool {
        const waiting = win32.pipeWaiting(pipe) orelse return true;
        return waiting != 0;
    }
    fn read(pipe: Handle, into: []u8) rpc.Transport.Error!usize {
        const waiting = win32.pipeWaiting(pipe) orelse return error.LinkDown;
        if (waiting == 0) return 0;
        const len: win32.DWORD = @intCast(@min(into.len, waiting));
        var got: win32.DWORD = 0;
        if (!win32.ReadFile(pipe, into.ptr, len, &got, null).toBool() or got == 0) return error.LinkDown;
        return got;
    }
};

test "stdio adapter exposes the shared byte transport" {
    var io: @This().Stdio = .{};
    const wire = io.transport();
    try std.testing.expect(wire.poll() <= 1);
}

test "process stdio on a posix host is stdin and stdout" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = @This().Stdio.process();
    try std.testing.expectEqual(@as(std.posix.fd_t, 0), io.input);
    try std.testing.expectEqual(@as(std.posix.fd_t, 1), io.output);
}

test "invalid stdio descriptors surface LinkDown instead of hanging" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var io: @This().Stdio = .{ .input = -1, .output = -1 };
    const wire = io.transport();
    try std.testing.expectEqual(@as(usize, 1), wire.poll());
    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.LinkDown, wire.vtable.receive(wire.ctx, &buf));
    try std.testing.expectError(error.LinkDown, wire.vtable.send(wire.ctx, "ping"));
}

test "stdio transport returns LinkDown on pipe EOF while poll reports ready" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fds: [2]std.c.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), std.c.pipe(&fds));
    defer _ = std.c.close(fds[0]);

    var io: @This().Stdio = .{ .input = fds[0], .output = fds[1] };
    const wire = io.transport();
    try wire.vtable.send(wire.ctx, "ok");
    _ = std.c.close(fds[1]);

    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), wire.vtable.poll(wire.ctx));
    try std.testing.expectEqual(@as(usize, 2), try wire.vtable.receive(wire.ctx, &buf));
    try std.testing.expectEqualStrings("ok", buf[0..2]);

    try std.testing.expectEqual(@as(usize, 1), wire.vtable.poll(wire.ctx));
    try std.testing.expectError(error.LinkDown, wire.vtable.receive(wire.ctx, &buf));
}
