//! Native operations on std.Io.net's Windows AFD handles. The caller owns
//! the handle; every batch is canceled and drained before its buffers die.
const builtin = @import("builtin");
const std = @import("std");

const ready = @import("ready.zig");
const worker = @import("../worker.zig");

const windows = std.os.windows;

pub const limits = struct {
    /// Bound native buffering and give the caller a deadline check between
    /// chunks, even when AFD could buffer a much larger request at once.
    pub const send_bytes: usize = 64 * 1024;
};

pub const Error = error{ SystemResources, Timeout, ConnectionReset, BrokenPipe, Unexpected };

const Events = struct {
    const receive: u32 = 0x0001;
    const disconnect: u32 = 0x0008;
    const abort: u32 = 0x0010;
    const local_close: u32 = 0x0020;
    const accept: u32 = 0x0080;
    const connect_fail: u32 = 0x0100;
    const closed = disconnect | abort | local_close | connect_fail;
};

// One-handle AFD poll ABI, as described by libuv include/uv/win.h:187-198.
// https://github.com/libuv/libuv/blob/v1.x/include/uv/win.h
// Copyright Joyent, Inc. and other Node contributors. All rights reserved.
// Permission is hereby granted, free of charge, to any person obtaining a
// copy of this software and associated documentation files (the "Software"),
// to deal in the Software without restriction, including without limitation
// the rights to use, copy, modify, merge, publish, distribute, sublicense,
// and/or sell copies of the Software, and to permit persons to whom the
// Software is furnished to do so, subject to the following conditions:
// The above copyright notice and this permission notice shall be included
// in all copies or substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS
// OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL
// THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
// DEALINGS IN THE SOFTWARE.
pub const PollHandle = extern struct { handle: windows.HANDLE, events: u32, status: windows.NTSTATUS };
pub const PollInfo = extern struct { timeout: i64, count: u32, exclusive: u32, handles: [1]PollHandle };
pub const Ready = struct { readable: bool = false, hung_up: bool = false };

pub fn wait(io: std.Io, handle: windows.HANDLE, ms: i32) Error!Ready {
    var info: PollInfo = .{
        .timeout = if (ms < 0) std.math.maxInt(i64) else -@as(i64, ms) * 10_000,
        .count = 1,
        .exclusive = 0,
        .handles = .{
            .{
                .handle = handle,
                .events = Events.receive | Events.accept | Events.closed,
                .status = .SUCCESS,
            },
        },
    };
    const timeout: std.Io.Timeout = if (ms < 0) .none else .{
        .duration = .{ .raw = .fromMilliseconds(@as(i64, ms) + 500), .clock = .awake },
    };
    const result = try control(
        io,
        handle,
        windows.IOCTL.AFD.POLL,
        std.mem.asBytes(&info),
        std.mem.asBytes(&info),
        timeout,
    );
    if (result.u.Status == .TIMEOUT) return .{};
    _ = try check(result);
    if (info.count == 0) return .{};
    if (info.count != 1 or info.handles[0].handle != handle) return error.Unexpected;
    _ = try check(.{ .u = .{ .Status = info.handles[0].status }, .Information = 0 });
    const got = info.handles[0].events;
    return .{ .readable = got & (Events.receive | Events.accept) != 0, .hung_up = got & Events.closed != 0 };
}

pub fn receive(io: std.Io, handle: windows.HANDLE, bytes: []u8, peek: bool, timeout: std.Io.Timeout) Error!usize {
    if (bytes.len == 0) return 0;
    const buffers = [_]windows.AFD.WSABUF(.@"var"){
        .{ .len = @intCast(@min(bytes.len, std.math.maxInt(u32))), .buf = bytes.ptr },
    };
    const info: windows.AFD.RECV_INFO = .{
        .BufferArray = &buffers,
        .BufferCount = 1,
        .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
        .TdiFlags = .{ .NORMAL = true, .PEEK = peek },
    };
    return check(try control(io, handle, windows.IOCTL.AFD.RECEIVE, std.mem.asBytes(&info), &.{}, timeout));
}

pub fn send(io: std.Io, handle: windows.HANDLE, bytes: []const u8, timeout: std.Io.Timeout) Error!usize {
    if (bytes.len == 0) return 0;
    const buffers = [_]windows.AFD.WSABUF(.@"const"){
        .{ .len = @intCast(@min(bytes.len, limits.send_bytes)), .buf = bytes.ptr },
    };
    const info: windows.AFD.SEND_INFO = .{
        .BufferArray = &buffers,
        .BufferCount = 1,
        .AfdFlags = .{ .NO_FAST_IO = true, .OVERLAPPED = true },
        .TdiFlags = .{},
    };
    return check(try control(io, handle, windows.IOCTL.AFD.SEND, std.mem.asBytes(&info), &.{}, timeout));
}

fn control(
    io: std.Io,
    handle: windows.HANDLE,
    code: windows.CTL_CODE,
    in: []const u8,
    out: []u8,
    timeout: std.Io.Timeout,
) Error!windows.IO_STATUS_BLOCK {
    var storage: [1]std.Io.Operation.Storage = undefined;
    var batch = std.Io.Batch.init(&storage);
    defer cancel(io, &batch);
    batch.addAt(0, .{ .device_io_control = .{
        .file = .{ .handle = handle, .flags = .{ .nonblocking = true } },
        .code = code,
        .in = in,
        .out = out,
    } });
    batch.awaitConcurrent(io, timeout) catch |err| return switch (err) {
        error.Timeout => error.Timeout,
        else => error.SystemResources,
    };
    const completed = batch.next() orelse return error.Unexpected;
    return completed.result.device_io_control;
}

fn cancel(io: std.Io, batch: *std.Io.Batch) void {
    // Zig 0.17's Windows batchCancel first enters an infinite alertable
    // wait, before issuing NtCancelIoFileEx. Wake that first wait even when
    // the pending request has no completion APC yet; cancel then drains it.
    if (batch.pending.head != .none) {
        const status = windows.ntdll.NtAlertThread(windows.GetCurrentThread());
        std.debug.assert(status == .SUCCESS);
    }
    batch.cancel(io);
}

fn check(result: windows.IO_STATUS_BLOCK) Error!usize {
    return switch (result.u.Status) {
        .SUCCESS => result.Information,
        .CONNECTION_RESET, .REMOTE_DISCONNECT => error.ConnectionReset,
        .PIPE_BROKEN, .LOCAL_DISCONNECT => error.BrokenPipe,
        .IO_TIMEOUT, .TIMEOUT => error.Timeout,
        .INSUFFICIENT_RESOURCES => error.SystemResources,
        else => error.Unexpected,
    };
}

const afd = @This();

test "AFD receive timeouts drain requests before stack buffers are reused" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(afd.PollInfo));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(afd.PollInfo, "handles"));
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    const client = try listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
    defer client.close(std.testing.io);
    try std.testing.expect((try ready.wait(std.testing.io, listener.socket.handle, 1000)).any());
    const peer = try listener.accept(std.testing.io);
    defer peer.close(std.testing.io);
    for (0..32) |_| {
        var buffer: [1]u8 = .{0x55};
        try std.testing.expectError(
            error.Timeout,
            afd.receive(
                std.testing.io,
                peer.socket.handle,
                &buffer,
                false,
                .{ .duration = .{
                    .raw = .fromMilliseconds(1),
                    .clock = .awake,
                } },
            ),
        );
        try std.testing.expectEqual(@as(u8, 0x55), buffer[0]);
        try ready.sendAll(std.testing.io, client.socket.handle, "x", 1000);
        try std.testing.expect((try ready.wait(std.testing.io, peer.socket.handle, 1000)).readable);
        try std.testing.expectEqual(
            @as(usize, 1),
            try afd.receive(
                std.testing.io,
                peer.socket.handle,
                &buffer,
                false,
                .{ .duration = .{
                    .raw = .fromMilliseconds(1000),
                    .clock = .awake,
                } },
            ),
        );
        try std.testing.expectEqual(@as(u8, 'x'), buffer[0]);
    }
}

test "AFD reports peer reset after a close with unread data" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    const client = try listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
    defer client.close(std.testing.io);
    try std.testing.expect((try ready.wait(std.testing.io, listener.socket.handle, 1000)).any());
    const peer = try listener.accept(std.testing.io);
    try ready.sendAll(std.testing.io, client.socket.handle, "unread", 1000);
    try std.testing.expect((try ready.wait(std.testing.io, peer.socket.handle, 1000)).readable);
    peer.close(std.testing.io);
    var buffer: [1]u8 = undefined;
    try std.testing.expectError(
        error.ConnectionReset,
        afd.receive(
            std.testing.io,
            client.socket.handle,
            &buffer,
            false,
            .{ .duration = .{
                .raw = .fromMilliseconds(1000),
                .clock = .awake,
            } },
        ),
    );
}

test "native partial send progresses through the host send loop without changing payload bytes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(std.testing.io, .{});
    defer listener.deinit(std.testing.io);
    const client = try listener.socket.address.connect(std.testing.io, .{ .mode = .stream });
    defer client.close(std.testing.io);
    try std.testing.expect((try ready.wait(std.testing.io, listener.socket.handle, 1000)).any());
    const peer = try listener.accept(std.testing.io);
    defer peer.close(std.testing.io);
    const sent = try std.testing.allocator.alloc(u8, 200_003);
    defer std.testing.allocator.free(sent);
    const received = try std.testing.allocator.alloc(u8, sent.len);
    defer std.testing.allocator.free(received);
    for (sent, 0..) |*byte, index| {
        byte.* = @truncate(index * 31 + 17);
    }
    const timeout = (std.Io.Timeout{ .duration = .{
        .raw = .fromMilliseconds(2000),
        .clock = .awake,
    } }).toDeadline(std.testing.io);
    const wrote = try afd.send(std.testing.io, client.socket.handle, sent, timeout);
    try std.testing.expect(wrote > 0 and wrote < sent.len);
    std.debug.print("native first partial progress: {d}/{d}bytes\n", .{ wrote, sent.len });
    var drain: Drain = .{ .handle = peer.socket.handle, .bytes = received, .timeout = timeout };
    {
        // The peer must read while the remaining sends meet backpressure.
        const receiving = try worker.spawn(Drain.run, &drain);
        defer worker.join(receiving);
        try ready.sendAll(std.testing.io, client.socket.handle, sent[wrote..], 2000);
    }
    const at = try drain.result;
    try std.testing.expectEqual(sent.len, at);
    try std.testing.expectEqualSlices(u8, sent, received);
    try std.testing.expect(!(try ready.wait(std.testing.io, peer.socket.handle, 0)).any());
    std.debug.print("native partial progress: first{d}/{d}, exact received{d}bytes\n", .{ wrote, sent.len, at });
}

const Drain = struct {
    handle: std.posix.fd_t,
    bytes: []u8,
    timeout: std.Io.Timeout,
    result: afd.Error!usize = error.Unexpected,

    fn run(arg: *anyopaque) void {
        const self: *Drain = @ptrCast(@alignCast(arg));
        self.result = self.receive();
    }

    fn receive(self: *Drain) afd.Error!usize {
        var at: usize = 0;
        while (at < self.bytes.len) {
            const got = try afd.receive(std.testing.io, self.handle, self.bytes[at..], false, self.timeout);
            if (got == 0) return error.BrokenPipe;
            at += got;
        }
        return at;
    }
};
