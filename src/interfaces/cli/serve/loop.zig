//! The answer loop the serve front runs on one connected peer (RA8EMU-736).
const builtin = @import("builtin");
const std = @import("std");

const Listener = @import("ra8_rpc").host_listener.Listener;
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const served = @import("ra8_rpc").session.server;
const Service = @import("ra8_rpc").artifacts.service.Service;
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;
const Stdio = @import("ra8_rpc").stdio_transport.Stdio;
const win32 = @import("ra8_host").win32;
const Worker = @import("ra8_rpc").served_worker.Worker;

/// How long an idle server waits on its peer before checking again.
const idle_wait_ms = 20;
const active_wait_ms = 12;

pub const Buffers = struct {
    rx: []u8,
    tx: []u8,
    listener: ?*Listener = null,

    pub fn pump(self: Buffers, context: *served.Context) !void {
        if (context.session) |sess| {
            if (context.worker) |w| w.acquire();
            defer if (context.worker) |w| w.release();
            context.ext.drain(sess);
        }
        if (self.listener) |listener| {
            if (listener.gdb.items.len > 0) {
                if (context.worker) |w| w.acquire();
                defer if (context.worker) |w| w.release();
                listener.pumpGdb();
            }
            try listener.answer(context, self.tx);
        }
    }
};

/// What the peer's descriptor is, which decides how a hang-up shows.
pub const Link = enum { pipe, socket, unix_socket };

/// Set from a signal handler; the loops end at their next idle check.
pub var stopping = std.atomic.Value(bool).init(false);

/// Answer the client on stdin and stdout until stdin closes.
pub fn answerStdio(io: std.Io, context: *served.Context, buffers: Buffers) !void {
    var stdio = Stdio.process();
    try answer(io, context, stdio.transport(), stdio.input, .pipe, buffers);
}

/// Answer frames on `wire` until the peer behind `fd` closes or a stop is asked.
pub fn answer(
    io: std.Io,
    context: *served.Context,
    wire: served.rpc_lib.Transport,
    fd: std.posix.fd_t,
    link: Link,
    buffers: Buffers,
) !void {
    const host = try std.heap.page_allocator.create(served.Host);
    defer std.heap.page_allocator.destroy(host);
    host.initInPlace(wire, buffers.rx, context);
    defer host.deinit();
    while (true) {
        try buffers.pump(context);
        const polled = host.poll(buffers.tx) catch |err| {
            if (err == error.LinkDown and try closed(io, fd, link)) return;
            return err;
        };
        if (polled != .idle) continue;
        if (try shouldStop(io, fd, link, context.worker)) return;
    }
}

fn idleWaitMs(worker_opt: ?*const Worker) i32 {
    const w = worker_opt orelse return idle_wait_ms;
    return if (w.isActive()) active_wait_ms else idle_wait_ms;
}

fn shouldStop(io: std.Io, fd: std.posix.fd_t, link: Link, worker_opt: ?*const Worker) !bool {
    if (stopping.load(.acquire)) return true;
    return closedWait(io, fd, link, idleWaitMs(worker_opt));
}

pub fn closed(io: std.Io, fd: std.posix.fd_t, link: Link) !bool {
    return closedWait(io, fd, link, idle_wait_ms);
}

pub fn closedNow(io: std.Io, fd: std.posix.fd_t, link: Link) !bool {
    return closedWait(io, fd, link, 0);
}

/// Wait briefly on `fd`; true once the peer hung up with nothing left to read.
/// A socket reports that as readable with zero bytes behind it, so the socket
/// is peeked. A pipe reports HUP: alone on Linux once it is drained, but with
/// readable beside it on Darwin whether or not bytes are left, so a pipe that
/// reads as both is asked what it still holds.
fn closedWait(io: std.Io, fd: std.posix.fd_t, link: Link, wait_ms: i32) !bool {
    if (on_windows and link == .pipe) return pipeClosed(fd, @intCast(wait_ms));
    const ready = if (link == .unix_socket)
        try sock_unix.wait(io, fd, wait_ms)
    else
        try sock_ready.wait(io, fd, wait_ms);
    if (!ready.readable) return ready.hung_up;
    if (link == .pipe) return ready.hung_up and sock_ready.pipeDrained(fd);
    return peerGone(io, fd, link == .unix_socket);
}

const on_windows = builtin.os.tag == .windows;

/// Windows pipes have no wait; an empty pipe sleeps the wait instead.
fn pipeClosed(pipe: std.posix.fd_t, wait_ms: u32) bool {
    const waiting = win32.pipeWaiting(pipe) orelse return true;
    if (waiting == 0) win32.Sleep(wait_ms);
    return false;
}

/// Peek one byte: zero bytes means the peer closed its end.
fn peerGone(io: std.Io, fd: std.posix.fd_t, is_unix: bool) bool {
    var byte: [1]u8 = undefined;
    const got = if (is_unix) sock_unix.takeByte(io, fd, &byte, true) else sock_ready.takeByte(io, fd, &byte, true);
    return (got orelse return true) == 0;
}

/// Stdio remains open for a fresh greeting after importing a replacement.
pub fn answerStdioManaged(io: std.Io, service: *Service) !void {
    var stdio = Stdio.process();
    try answerManaged(io, service, stdio.transport(), stdio.input, .pipe);
}

pub fn answerManaged(
    io: std.Io,
    service: *Service,
    wire: served.rpc_lib.Transport,
    fd: std.posix.fd_t,
    link: Link,
) !void {
    while (true) {
        const prev_ro = service.active.?.context.read_only;
        const prev_principal = service.active.?.context.principal;
        if (!try managedSession(io, service, wire, fd, link)) return;
        service.activate();
        if (service.active) |next| {
            next.context.read_only = prev_ro;
            next.context.principal = prev_principal;
        }
        // Socket peers reconnect after their commit reply; stdio starts a new handshake.
        if (link != .pipe) return;
    }
}

fn managedSession(
    io: std.Io,
    service: *Service,
    wire: served.rpc_lib.Transport,
    fd: std.posix.fd_t,
    link: Link,
) !bool {
    const source = service.active.?;
    const host = try std.heap.page_allocator.create(served.Host);
    defer std.heap.page_allocator.destroy(host);
    host.initInPlace(wire, source.rx, &source.context);
    defer host.deinit();
    errdefer service.discardPending();
    while (true) {
        const polled = host.poll(source.tx) catch |err| {
            service.discardPending();
            if (err == error.LinkDown and try closed(io, fd, link)) return false;
            return err;
        };
        if (service.pending != null) return true;
        if (polled != .idle) continue;
        if (try shouldStop(io, fd, link, source.context.worker)) return false;
    }
}

const Transport = served.rpc_lib.Transport;

/// Writes all of `bytes` to a pipe end, as the client side of the test.
fn send(fd: std.posix.fd_t, bytes: []const u8) !void {
    const end: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    try end.writeStreamingAll(std.testing.io, bytes);
}

test "a pipe whose writer is still there is not closed" {
    const ends = try ra8_host.pipe_pair.create(.{});
    defer ra8_host.read.close(ends[0]);
    defer ra8_host.read.close(ends[1]);
    try std.testing.expect(!try closed(std.testing.io, ends[0], .pipe));
    try send(ends[1], "ok");
    try std.testing.expect(!try closed(std.testing.io, ends[0], .pipe));
}

test "bytes left behind a hung-up writer keep the pipe open until they are read" {
    const ends = try ra8_host.pipe_pair.create(.{});
    defer ra8_host.read.close(ends[0]);
    try send(ends[1], "ok");
    ra8_host.read.close(ends[1]);
    try std.testing.expect(!try closed(std.testing.io, ends[0], .pipe));
    var bytes: [8]u8 = undefined;
    const file: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    var reader = file.reader(std.testing.io, &.{});
    try std.testing.expectEqual(@as(usize, 2), try reader.interface.readSliceShort(&bytes));
    try std.testing.expect(try closed(std.testing.io, ends[0], .pipe));
}

test "a pipe whose writer hung up with nothing sent is closed" {
    const ends = try ra8_host.pipe_pair.create(.{});
    defer ra8_host.read.close(ends[0]);
    ra8_host.read.close(ends[1]);
    try std.testing.expect(try closed(std.testing.io, ends[0], .pipe));
}

const FailedTransport = struct {
    failure: Transport.Error,
    receives: usize = 0,

    fn wire(self: *FailedTransport) Transport {
        return .{ .ctx = self, .vtable = &.{ .send = write, .receive = receive, .poll = poll } };
    }

    fn write(_: *anyopaque, _: []const u8) Transport.Error!void {
        return error.LinkDown;
    }

    fn receive(ctx: *anyopaque, _: []u8) Transport.Error!usize {
        const self: *FailedTransport = @ptrCast(@alignCast(ctx));
        self.receives += 1;
        return self.failure;
    }

    fn poll(_: *anyopaque) usize {
        return 1;
    }
};

fn answerFailure(fd: std.posix.fd_t, failure: Transport.Error) !void {
    // The failing receive never dispatches a frame or accesses the live core.
    var session: ra8_session.api.Session = .{ .live = undefined };
    var context: served.Context = .{ .session = &session, .scratch = &.{} };
    const rx = try std.testing.allocator.alloc(u8, served.Server.Env.max_frame);
    defer std.testing.allocator.free(rx);
    var tx: [2048]u8 = undefined;
    var failed: FailedTransport = .{ .failure = failure };
    const result = answer(std.testing.io, &context, failed.wire(), fd, .pipe, .{ .rx = rx, .tx = &tx });
    try std.testing.expectEqual(@as(usize, 1), failed.receives);
    return result;
}

fn drainedPipe() !std.posix.fd_t {
    const ends = try ra8_host.pipe_pair.create(.{});
    errdefer ra8_host.read.close(ends[0]);
    {
        defer ra8_host.read.close(ends[1]);
        try send(ends[1], "ok");
    }
    try std.testing.expect(!try closed(std.testing.io, ends[0], .pipe));
    var bytes: [2]u8 = undefined;
    const file: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    var reader = file.reader(std.testing.io, &.{});
    try reader.interface.readSliceAll(&bytes);
    try std.testing.expectEqualStrings("ok", &bytes);
    try std.testing.expect(try closed(std.testing.io, ends[0], .pipe));
    return ends[0];
}

test "drained closed pipe preserves non-LinkDown transport errors" {
    const fd = try drainedPipe();
    defer ra8_host.read.close(fd);
    try std.testing.expectError(error.BadMessage, answerFailure(fd, error.BadMessage));
    try std.testing.expectError(error.LinkFull, answerFailure(fd, error.LinkFull));
}

test "drained closed pipe completes normally after LinkDown" {
    const fd = try drainedPipe();
    defer ra8_host.read.close(fd);
    try answerFailure(fd, error.LinkDown);
}

test "pipe with a live writer preserves LinkDown" {
    const ends = try ra8_host.pipe_pair.create(.{});
    defer for (ends) |fd| {
        ra8_host.read.close(fd);
    };
    try std.testing.expectError(error.LinkDown, answerFailure(ends[0], error.LinkDown));
}
