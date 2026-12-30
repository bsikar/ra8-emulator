//! HTTP/1.1 header extraction and security checks for Mode 3 Streamable HTTP
//! (`RA8EMU-1509`): `?token=` rejection, Host/Origin/Sec-Fetch-Site checks.
const builtin = @import("builtin");
const ra8_host = @import("ra8_host");
const std = @import("std");

const sock_ready = ra8_host.sock.ready;
const win_sol_socket: c_int = 0xffff;
const win_so_sndtimeo: c_int = 0x1005;
const win_sd_both: c_int = 2;

extern "ws2_32" fn setsockopt(
    s: std.Io.net.Socket.Handle,
    level: c_int,
    optname: c_int,
    optval: [*]const u8,
    optlen: c_int,
) callconv(.winapi) c_int;
extern "ws2_32" fn shutdown(s: std.Io.net.Socket.Handle, how: c_int) callconv(.winapi) c_int;

pub fn setSocketWriteTimeout(handle: std.Io.net.Socket.Handle, write_ms: u32) void {
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    if (comptime builtin.os.tag == .windows) {
        var w_val: u32 = write_ms;
        _ = setsockopt(handle, win_sol_socket, win_so_sndtimeo, std.mem.asBytes(&w_val).ptr, @sizeOf(u32));
        return;
    }
    if (comptime !@hasDecl(std.posix, "SOL") or !@hasDecl(std.posix, "SO")) return;
    const tv: std.posix.timeval = .{
        .sec = @intCast(write_ms / 1000),
        .usec = @intCast((write_ms % 1000) * 1000),
    };
    std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv)) catch |err| {
        std.log.debug("mcp-http: setsockopt SNDTIMEO failed: {s}", .{@errorName(err)});
    };
}

pub fn shutdownSocket(handle: std.Io.net.Socket.Handle) void {
    if (comptime builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    if (comptime builtin.os.tag == .windows) {
        _ = shutdown(handle, win_sd_both);
        return;
    }
    _ = std.c.shutdown(handle, std.posix.SHUT.RDWR);
}

pub fn waitReadable(
    io: std.Io,
    handle: std.Io.net.Socket.Handle,
    stopping: *const std.atomic.Value(bool),
    deadline: std.Io.Timestamp,
) bool {
    while (true) {
        if (stopping.load(.acquire)) return false;
        const rem_ms = std.Io.Clock.awake.now(io).durationTo(deadline).toMilliseconds();
        if (rem_ms <= 0) return false;
        const slice_ms: i32 = @intCast(@min(rem_ms, 50));
        const ready = sock_ready.wait(io, handle, slice_ms) catch return false;
        if (ready.any()) return true;
    }
}

/// Cross-platform deadline-bounded `std.Io.Reader` over a TCP stream that polls
/// before reading so timeouts and `stop()` never trigger POSIX `EAGAIN` panics.
pub const DeadlineReader = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    stopping: *const std.atomic.Value(bool),
    deadline: std.Io.Timestamp,
    interface: std.Io.Reader,

    pub fn init(
        io: std.Io,
        stream: std.Io.net.Stream,
        stopping: *const std.atomic.Value(bool),
        deadline: std.Io.Timestamp,
        buffer: []u8,
    ) DeadlineReader {
        return .{
            .io = io,
            .stream = stream,
            .stopping = stopping,
            .deadline = deadline,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *DeadlineReader = @alignCast(@fieldParentPtr("interface", io_r));
        if (!waitReadable(self.io, self.stream.socket.handle, self.stopping, self.deadline)) {
            return error.ReadFailed;
        }
        var iovecs: [4][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs, data);
        const result = self.stream.readWithControl(self.io, iovecs[0..dest_n], &.{}) catch return error.ReadFailed;
        if (result.data_len == 0) return error.EndOfStream;
        if (result.data_len > data_size) {
            self.interface.end += result.data_len - data_size;
            return data_size;
        }
        return result.data_len;
    }
};

pub const ExtractedHeaders = struct {
    target: []const u8,
    method: std.http.Method,
    version: std.http.Version,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    sec_fetch_site: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    accept: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    last_event_id: ?[]const u8 = null,
    protocol_version: ?[]const u8 = null,
};

pub fn extractHeaders(arena: std.mem.Allocator, request: *const std.http.Server.Request) !ExtractedHeaders {
    var out: ExtractedHeaders = .{
        .target = try arena.dupe(u8, request.head.target),
        .method = request.head.method,
        .version = request.head.version,
    };
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        if (!try applySecurityHeader(arena, h.name, h.value, &out)) {
            try applyMcpHeader(arena, h.name, h.value, &out);
        }
    }
    return out;
}

fn assignOnce(arena: std.mem.Allocator, slot: *?[]const u8, value: []const u8) !void {
    if (slot.* != null) return error.DuplicateSecurityHeader;
    slot.* = try arena.dupe(u8, value);
}

fn applySecurityHeader(
    arena: std.mem.Allocator,
    name: []const u8,
    value: []const u8,
    out: *ExtractedHeaders,
) !bool {
    const slot: *?[]const u8 = if (std.ascii.eqlIgnoreCase(name, "host"))
        &out.host
    else if (std.ascii.eqlIgnoreCase(name, "origin"))
        &out.origin
    else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-site"))
        &out.sec_fetch_site
    else if (std.ascii.eqlIgnoreCase(name, "authorization"))
        &out.authorization
    else
        return false;
    try assignOnce(arena, slot, value);
    return true;
}

fn applyMcpHeader(
    arena: std.mem.Allocator,
    name: []const u8,
    value: []const u8,
    out: *ExtractedHeaders,
) !void {
    if (std.ascii.eqlIgnoreCase(name, "accept")) {
        out.accept = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
        out.content_type = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "mcp-session-id")) {
        out.session_id = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "last-event-id")) {
        out.last_event_id = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "mcp-protocol-version")) {
        out.protocol_version = try arena.dupe(u8, value);
    }
}

pub fn isLoopbackAddress(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |v4| v4.bytes[0] == 127,
        .ip6 => |v6| isLoopbackV6(v6.bytes),
    };
}

fn isLoopbackV6(bytes: [16]u8) bool {
    const loopback6 = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    if (std.mem.eql(u8, &bytes, &loopback6)) return true;
    const v4_prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    return std.mem.eql(u8, bytes[0..12], &v4_prefix) and bytes[12] == 127;
}

pub fn hasQueryTokenParam(target: []const u8) bool {
    const qmark = std.mem.indexOfScalar(u8, target, '?') orelse return false;
    var it = std.mem.splitScalar(u8, target[qmark + 1 ..], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.ascii.eqlIgnoreCase(pair[0..eq], "token")) return true;
    }
    return false;
}

pub fn stripQuery(target: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, target, '?')) |qmark| return target[0..qmark];
    return target;
}

pub const HostCheck = enum { ok, missing, forbidden };

pub fn validateHost(
    host_opt: ?[]const u8,
    version: std.http.Version,
    allowed_hosts: []const []const u8,
    public_url: ?[]const u8,
) HostCheck {
    _ = version;
    const host = host_opt orelse return .missing;
    if (host.len == 0) return .missing;
    if (allowed_hosts.len > 0) {
        for (allowed_hosts) |allowed| {
            if (std.ascii.eqlIgnoreCase(host, allowed)) return .ok;
        }
        return .forbidden;
    }
    if (isLoopbackHost(host)) return .ok;
    if (public_url) |u| {
        if (extractUrlHost(u)) |pub_host| {
            if (std.ascii.eqlIgnoreCase(host, pub_host)) return .ok;
        }
    }
    return .forbidden;
}

fn isCleanOrigin(origin: []const u8) bool {
    if (origin.len == 0 or std.ascii.eqlIgnoreCase(origin, "null")) return false;
    for (origin) |c| {
        if (c <= 0x20 or c == 0x7F) return false;
    }
    return true;
}

fn matchesAnyIgnoreCase(needle: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(needle, item)) return true;
    }
    return false;
}

pub fn validateOrigin(
    origin_opt: ?[]const u8,
    allowed_origins: []const []const u8,
    public_url: ?[]const u8,
) bool {
    const origin = origin_opt orelse return true;
    if (!isCleanOrigin(origin)) return false;
    if (allowed_origins.len > 0) return matchesAnyIgnoreCase(origin, allowed_origins);
    if (isLoopbackOrigin(origin)) return true;
    const u = public_url orelse return false;
    const pub_origin = extractUrlOrigin(u) orelse return false;
    return std.ascii.eqlIgnoreCase(origin, pub_origin);
}

pub fn isLoopbackHost(host: []const u8) bool {
    if (host.len == 0) return false;
    var host_only = host;
    if (host[0] == '[') {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        host_only = host[0 .. end + 1];
        if (end + 1 < host.len) {
            if (host[end + 1] != ':') return false;
            _ = std.fmt.parseInt(u16, host[end + 2 ..], 10) catch return false;
        }
    } else if (std.mem.indexOfScalar(u8, host, ':')) |colon| {
        host_only = host[0..colon];
        _ = std.fmt.parseInt(u16, host[colon + 1 ..], 10) catch return false;
    }
    return std.ascii.eqlIgnoreCase(host_only, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host_only, "localhost") or
        std.ascii.eqlIgnoreCase(host_only, "[::1]");
}

fn isLoopbackOrigin(origin: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, origin, "http://"))
        origin["http://".len..]
    else if (std.mem.startsWith(u8, origin, "https://"))
        origin["https://".len..]
    else
        return false;
    if (std.mem.indexOfAny(u8, rest, "/?#@ \t\r\n") != null) return false;
    return isLoopbackHost(rest);
}

fn extractUrlHost(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const after = url[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    const host = after[0..slash];
    return if (host.len > 0) host else null;
}

fn extractUrlOrigin(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const after = url[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    return if (slash > 0) url[0 .. scheme_end + 3 + slash] else null;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn acceptContains(accept: ?[]const u8, needle: []const u8) bool {
    const a = accept orelse return false;
    return containsIgnoreCase(a, needle);
}

pub fn sendSimple(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !bool {
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
        },
    });
    return false;
}

pub fn sendUnauthorized(
    request: *std.http.Server.Request,
    www_authenticate: []const u8,
    reason: []const u8,
) !bool {
    var body_buf: [256]u8 = undefined;
    const body = std.fmt.bufPrint(&body_buf, "{{\"error\":\"{s}\"}}", .{reason}) catch "{\"error\":\"unauthorized\"}";
    try request.respond(body, .{
        .status = .unauthorized,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "www-authenticate", .value = www_authenticate },
        },
    });
    return false;
}

test "http_security rejects query token, Origin null, and non-loopback Host" {
    try std.testing.expect(hasQueryTokenParam("/mcp?token=abc"));
    try std.testing.expect(!hasQueryTokenParam("/mcp?foo=bar"));
    try std.testing.expect(!validateOrigin("null", &.{}, null));
    try std.testing.expect(validateOrigin("http://127.0.0.1:8765", &.{}, null));
    try std.testing.expect(validateOrigin("https://mcp.example.com", &.{}, "https://mcp.example.com/mcp"));
    try std.testing.expectEqual(HostCheck.ok, validateHost("127.0.0.1:8765", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(HostCheck.forbidden, validateHost("evil.example", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(
        HostCheck.ok,
        validateHost("mcp.example.com", .@"HTTP/1.1", &.{}, "https://mcp.example.com/mcp"),
    );
    try std.testing.expectEqual(
        HostCheck.missing,
        validateHost(null, .@"HTTP/1.0", &.{"mcp.example.com"}, "https://mcp.example.com/mcp"),
    );
    try std.testing.expectEqual(HostCheck.missing, validateHost(null, .@"HTTP/1.0", &.{}, null));
}
