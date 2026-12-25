//! Cross-platform Unix domain stream sockets (RA8EMU-1279).
//! Windows routes AF_UNIX through Winsock2 (afunix.sys) rather than Zig's
//! raw \Device\Afd\Endpoint open, which exits AddressFamilyUnsupported on
//! Windows releases without AFD AF_UNIX support. POSIX delegates to std.Io.net.
const builtin = @import("builtin");
const posix_connect = @import("posix_connect.zig");
const sock_common = @import("sock.zig");
const sock_path = @import("path.zig");
const sock_ready = @import("ready.zig");
const std = @import("std");
const win32 = @import("../win32.zig");
const win_sock = @import("windows.zig");

const on_windows = builtin.os.tag == .windows;

pub const Handle = sock_ready.Handle;
pub const Ready = sock_ready.Ready;
pub const max_path_len: usize = if (on_windows) 107 else @sizeOf(@FieldType(std.posix.sockaddr.un, "path")) - 1;

const backlog: c_int = 128;
const connect_timeout_ms: i64 = 5000;
const probe_timeout_ms: i32 = 50;

pub const Error = sock_common.Error || error{
    NameTooLong,
    AddressInUse,
    AddressUnavailable,
    AddressFamilyUnsupported,
    BadPathName,
    FileNotFound,
};

const win = struct {
    const af_unix: c_int = 1;
    const sock_stream: c_int = 1;
    const wsa_addr_in_use: c_int = 10048;

    const SockaddrUn = extern struct {
        family: u16 = 1,
        path: [108]u8 = @splat(0),
    };

    extern "ws2_32" fn bind(s: win32.HANDLE, name: *const SockaddrUn, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(s: win32.HANDLE, limit: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn accept(s: win32.HANDLE, addr: ?*anyopaque, len: ?*c_int) callconv(.winapi) win32.HANDLE;
    extern "ws2_32" fn connect(s: win32.HANDLE, name: *const SockaddrUn, len: c_int) callconv(.winapi) c_int;
};

/// Bound Unix domain stream listener that unlinks its path on deinit.
pub const Listener = struct {
    win_fd: if (on_windows) Handle else void = if (on_windows) win32.invalid_handle else {},
    posix_server: if (on_windows) void else std.Io.net.Server = if (on_windows) {} else undefined,
    path_buf: [max_path_len + 1]u8 = undefined,
    path_len: u8 = 0,
    unlink_on_deinit: bool = false,

    /// Bind and listen on `raw_path`, unlinking a stale socket file if no live listener responds.
    pub fn bind(io: std.Io, raw_path: []const u8) !Listener {
        var scratch: [std.fs.max_path_bytes]u8 = undefined;
        const path = try resolvePath(io, raw_path, &scratch);
        var self: Listener = .{};
        if (path.len > self.path_buf.len) return error.NameTooLong;
        @memcpy(self.path_buf[0..path.len], path);
        self.path_len = @intCast(path.len);
        self.unlink_on_deinit = !(path.len > 0 and path[0] == 0);
        if (on_windows) {
            self.win_fd = try bindWindows(io, path);
        } else {
            self.posix_server = try bindPosix(io, path);
        }
        return self;
    }

    pub fn handle(self: *const Listener) Handle {
        return if (on_windows) self.win_fd else self.posix_server.socket.handle;
    }

    pub fn accept(self: *Listener, io: std.Io) !std.Io.net.Stream {
        if (!on_windows) {
            if (!(try wait(io, self.handle(), 0)).readable) return error.WouldBlock;
            return self.posix_server.accept(io);
        }
        const client = win.accept(self.win_fd, null, null);
        if (client == win32.invalid_handle) return mapLastWinError();
        errdefer win_sock.close(client);
        try win_sock.setNonblocking(client);
        return wrapWinStream(client);
    }

    pub fn deinit(self: *Listener, io: std.Io) void {
        if (on_windows) {
            if (self.win_fd != win32.invalid_handle) {
                win_sock.close(self.win_fd);
                self.win_fd = win32.invalid_handle;
            }
        } else {
            self.posix_server.deinit(io);
        }
        if (self.unlink_on_deinit) {
            self.unlink_on_deinit = false;
            const path = self.path_buf[0..self.path_len];
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => std.log.warn("sock: failed to unlink unix socket {s}: {t}", .{ path, err }),
            };
        }
    }
};

/// Connect to a Unix domain stream listener at `raw_path`.
pub fn connect(io: std.Io, raw_path: []const u8) !std.Io.net.Stream {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    const path = try resolvePath(io, raw_path, &scratch);
    if (!on_windows) return posix_connect.connect(io, path);
    const addr = try buildSockaddr(path);
    const s = try win_sock.openSocket(win.af_unix, win.sock_stream);
    errdefer win_sock.close(s);
    if (win.connect(s, &addr, @sizeOf(win.SockaddrUn)) == 0) return wrapWinStream(s);
    const err = mapLastWinError();
    if (err != error.WouldBlock) return err;
    try waitWinConnect(io, s, connect_timeout_ms);
    return wrapWinStream(s);
}

pub fn wait(io: std.Io, handle: Handle, ms: i32) error{SystemResources}!Ready {
    if (!on_windows) return sock_ready.wait(io, handle, ms);
    const revents = win_sock.poll(handle, win32.poll_in, ms) catch return error.SystemResources;
    return .{
        .readable = (revents & win32.poll_in) != 0,
        .hung_up = (revents & (win32.poll_hup | win32.poll_err)) != 0,
    };
}

pub fn takeByte(io: std.Io, handle: Handle, byte: *[1]u8, peek: bool) ?usize {
    if (!on_windows) return sock_ready.takeByte(io, handle, byte, peek);
    const flags: c_int = if (peek) win32.msg_peek else 0;
    const got = win32.recv(handle, byte, 1, flags);
    if (got < 0) return null;
    return @intCast(got);
}

pub fn read(_: std.Io, handle: Handle, into: []u8) error{LinkDown}!usize {
    if (into.len == 0) return 0;
    if (!on_windows) {
        const got = std.c.recv(handle, into.ptr, into.len, @intCast(std.posix.MSG.DONTWAIT));
        if (got < 0) {
            return switch (std.posix.errno(got)) {
                .AGAIN, .INTR => 0,
                else => error.LinkDown,
            };
        }
        return @intCast(got);
    }
    const len: c_int = @intCast(@min(into.len, std.math.maxInt(c_int)));
    const got = win32.recv(handle, into.ptr, len, 0);
    if (got == win_sock.socket_error) {
        if (win32.WSAGetLastError() == win32.wsa_would_block) return 0;
        return error.LinkDown;
    }
    return @intCast(got);
}

pub fn sendAll(io: std.Io, handle: Handle, bytes: []const u8, ms: u32) !void {
    if (!on_windows) return sock_ready.sendAll(io, handle, bytes, ms);
    const timeout = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(io);
    var at: usize = 0;
    while (at < bytes.len) {
        const remaining = timeout.toDurationFromNow(io).?.raw.toMilliseconds();
        if (remaining <= 0) return error.Timeout;
        const got = try sendWinChunk(handle, bytes[at..], remaining);
        if (got) |n| {
            if (n == 0) return error.BrokenPipe;
            at += n;
        }
    }
}

fn sendWinChunk(handle: Handle, chunk: []const u8, remaining: i64) !?usize {
    return win_sock.sendBytes(handle, chunk) catch |err| switch (err) {
        error.WouldBlock => {
            try waitWinWritable(handle, remaining);
            return null;
        },
        error.ConnectionReset, error.BrokenPipe => return error.BrokenPipe,
        else => return err,
    };
}

fn waitWinWritable(handle: Handle, remaining: i64) error{BrokenPipe}!void {
    const wait_ms: i32 = @intCast(@min(remaining, @as(i64, std.math.maxInt(i32))));
    const revents = win_sock.poll(handle, win32.poll_out, wait_ms) catch return error.BrokenPipe;
    if ((revents & (win32.poll_hup | win32.poll_err)) != 0 and (revents & win32.poll_out) == 0) {
        return error.BrokenPipe;
    }
}

pub fn shutdownSend(handle: Handle) !void {
    if (!on_windows) return sock_common.shutdownSend(handle);
    return win_sock.shutdownSend(handle);
}

pub fn close(io: std.Io, handle: Handle) void {
    if (on_windows) {
        win_sock.close(handle);
        return;
    }
    const stream: std.Io.net.Stream = .{ .socket = .{ .handle = handle, .address = .{ .ip4 = .loopback(0) } } };
    stream.close(io);
}

fn resolvePath(io: std.Io, raw: []const u8, scratch: *[std.fs.max_path_bytes]u8) ![]const u8 {
    if (on_windows) {
        if (raw.len == 0) return error.AddressUnavailable;
        if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.BadPathName;
        if (raw.len > max_path_len and std.fs.path.isAbsolute(raw)) return error.NameTooLong;
    }
    const resolved = try sock_path.unix(io, raw, scratch);
    const is_abstract = !on_windows and resolved.len > 0 and resolved[0] == 0;
    if (is_abstract) return resolved;
    const candidate = if (on_windows and
        resolved.len > max_path_len and
        !std.fs.path.isAbsolute(raw) and
        raw.len <= max_path_len)
        raw
    else
        resolved;
    if (candidate.len == 0) return error.AddressUnavailable;
    if (candidate.len > max_path_len) return error.NameTooLong;
    if (std.mem.indexOfScalar(u8, candidate, 0) != null) return error.BadPathName;
    return candidate;
}

fn buildSockaddr(path: []const u8) Error!win.SockaddrUn {
    if (path.len > max_path_len) return error.NameTooLong;
    var addr: win.SockaddrUn = .{};
    @memcpy(addr.path[0..path.len], path);
    addr.path[path.len] = 0;
    return addr;
}

fn bindWindows(io: std.Io, path: []const u8) !Handle {
    const addr = try buildSockaddr(path);
    return tryBindWindows(&addr) catch |err| switch (err) {
        error.AddressInUse => {
            if (isLiveListenerWindows(io, &addr)) return error.AddressInUse;
            std.Io.Dir.cwd().deleteFile(io, path) catch return error.AddressInUse;
            return tryBindWindows(&addr);
        },
        else => return err,
    };
}

fn tryBindWindows(addr: *const win.SockaddrUn) !Handle {
    const s = try win_sock.openSocket(win.af_unix, win.sock_stream);
    errdefer win_sock.close(s);
    if (win.bind(s, addr, @sizeOf(win.SockaddrUn)) == win_sock.socket_error) return mapLastWinError();
    if (win.listen(s, backlog) == win_sock.socket_error) return mapLastWinError();
    return s;
}

fn bindPosix(io: std.Io, path: []const u8) !std.Io.net.Server {
    const address = try std.Io.net.UnixAddress.init(path);
    if (!address.isAbstract()) {
        // Darwin can bind through a dangling symlink instead of returning EADDRINUSE.
        if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |stat| {
            if (stat.kind == .sym_link) return error.AddressInUse;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    return address.listen(io, .{}) catch |err| switch (err) {
        error.AddressInUse => {
            if (address.isAbstract()) return error.AddressInUse;
            try reclaimPosix(io, path);
            return address.listen(io, .{});
        },
        else => return err,
    };
}

fn reclaimPosix(io: std.Io, path: []const u8) error{AddressInUse}!void {
    const dir = std.Io.Dir.cwd();
    const before = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return error.AddressInUse;
    if (before.kind != .file and before.kind != .unix_domain_socket) return error.AddressInUse;
    if (!stalePosix(path, before.kind)) return error.AddressInUse;
    const after = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return error.AddressInUse;
    if (before.inode != after.inode or before.kind != after.kind or
        before.ctime.nanoseconds != after.ctime.nanoseconds) return error.AddressInUse;
    // POSIX has no conditional unlink. The parent directory must be trusted;
    // this recheck rejects replacements observed during the probe.
    dir.deleteFile(io, path) catch return error.AddressInUse;
}

/// Only definite stale endpoints permit reclamation. Darwin refuses stream
/// connections when a live backlog fills, so confirm refusal with a datagram
/// probe: a live stream endpoint reports PROTOTYPE regardless of backlog.
fn stalePosix(path: []const u8, kind: std.Io.File.Kind) bool {
    const stream = probePosix(path, std.posix.SOCK.STREAM) orelse return false;
    return switch (stream) {
        .NOTSOCK => kind == .file,
        .CONNREFUSED => switch (probePosix(path, std.posix.SOCK.DGRAM) orelse return false) {
            .NOTSOCK => kind == .file,
            .CONNREFUSED => true,
            else => false,
        },
        else => false,
    };
}

/// Read the kernel result directly: Darwin's NOTSOCK can describe a pathname
/// changing type, rather than a bad descriptor. Setup failures are inconclusive.
fn probePosix(path: []const u8, socket_type: u32) ?std.posix.E {
    const fd = std.c.socket(std.posix.AF.UNIX, socket_type, 0);
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    if (flags < 0) return null;
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return null;
    if (std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC)) < 0) return null;
    var addr: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    if (path.len >= addr.path.len) return null;
    @memcpy(addr.path[0..path.len], path);
    const len: std.posix.socklen_t = @intCast(@offsetOf(std.posix.sockaddr.un, "path") + path.len + 1);
    return std.posix.errno(std.c.connect(fd, @ptrCast(&addr), len));
}

fn isLiveListenerWindows(io: std.Io, addr: *const win.SockaddrUn) bool {
    const probe = win_sock.openSocket(win.af_unix, win.sock_stream) catch return false;
    defer win_sock.close(probe);
    if (win.connect(probe, addr, @sizeOf(win.SockaddrUn)) == 0) return true;
    if (mapLastWinError() != error.WouldBlock) return false;
    waitWinConnect(io, probe, probe_timeout_ms) catch |err| switch (err) {
        error.TimedOut => return true,
        else => return false,
    };
    return true;
}

fn waitWinConnect(io: std.Io, s: Handle, timeout_ms: i64) !void {
    const timeout = (std.Io.Timeout{
        .duration = .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake },
    }).toDeadline(
        io,
    );
    while (true) {
        const remaining = timeout.toDurationFromNow(io).?.raw.toMilliseconds();
        if (remaining <= 0) return error.TimedOut;
        const wait_ms: i32 = @intCast(@min(remaining, @as(i64, std.math.maxInt(i32))));
        const revents = try win_sock.poll(s, win32.poll_out, wait_ms);
        if (revents == 0) continue;
        try win_sock.finished(s);
        if ((revents & win32.poll_err) != 0 and (revents & win32.poll_out) == 0) return error.ConnectionRefused;
        return;
    }
}

fn wrapWinStream(handle: Handle) std.Io.net.Stream {
    return .{ .socket = .{ .handle = handle, .address = .{ .ip4 = .loopback(0) } } };
}

fn mapLastWinError() Error {
    return mapWinError(win32.WSAGetLastError());
}

fn mapWinError(code: c_int) Error {
    return switch (code) {
        2, 3, 10002 => error.FileNotFound,
        10047 => error.AddressFamilyUnsupported,
        win.wsa_addr_in_use => error.AddressInUse,
        10049 => error.AddressUnavailable,
        10063 => error.NameTooLong,
        else => win_sock.mapCode(code),
    };
}

test "unix socket resolvePath rejects empty embedded NUL and overlong paths" {
    var scratch: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectError(error.AddressUnavailable, resolvePath(std.testing.io, "", &scratch));
    try std.testing.expectError(error.BadPathName, resolvePath(std.testing.io, "bad\x00sock", &scratch));
    const overlong: [max_path_len + 16]u8 = @splat('a');
    try std.testing.expectError(error.NameTooLong, resolvePath(std.testing.io, &overlong, &scratch));
}
