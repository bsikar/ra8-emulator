//! `serve --listen unix:PATH|tcp:[HOST]:PORT` (RA8EMU-736, hardened in RA8EMU-1503):
//! bind, then serve multiplexed or managed clients until SIGINT, SIGTERM, SIGHUP,
//! or SIGQUIT. An empty host or `localhost` binds 127.0.0.1; any other host must be
//! an IP literal. The bound address goes to stderr, and a Unix socket path is removed
//! on exit.
const builtin = @import("builtin");
const std = @import("std");

const auth_policy = @import("ra8_rpc").auth_policy;
const Connection = @import("ra8_rpc").ws_transport.Connection;
const loop = @import("loop.zig");
const mux = @import("mux.zig");
const served = @import("ra8_rpc").session.server;
const Service = @import("ra8_rpc").artifacts.service.Service;
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;
const win32 = @import("ra8_host").win32;

/// How long the accept loop waits for a client before checking for a stop.
const accept_wait_ms = 20;

pub const ServeOptions = struct {
    auth_token: ?[]const u8 = null,
    auth_policy: ?*const auth_policy.PolicyFile = null,
    allow_hosts: []const []const u8 = &.{},
    allow_legacy_query_token: bool = false,
    read_only: bool = false,
};

pub const Spec = union(enum) {
    unix: []const u8,
    tcp: std.Io.net.IpAddress,

    pub fn parse(text: []const u8) !Spec {
        if (std.mem.startsWith(u8, text, "unix:")) {
            const path = text["unix:".len..];
            if (path.len == 0) return error.BadListen;
            return .{ .unix = path };
        }
        if (!std.mem.startsWith(u8, text, "tcp:")) return error.BadListen;
        const rest = text["tcp:".len..];
        const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return error.BadListen;
        const port = std.fmt.parseInt(u16, rest[colon + 1 ..], 10) catch return error.BadListen;
        const host = std.mem.trim(u8, rest[0..colon], "[]");
        const named = if (host.len == 0 or std.mem.eql(u8, host, "localhost")) "127.0.0.1" else host;
        return .{ .tcp = std.Io.net.IpAddress.parse(named, port) catch return error.BadListen };
    }
};

const Server = union(enum) {
    unix: sock_unix.Listener,
    tcp: std.Io.net.Server,

    fn deinit(self: *Server, io: std.Io) void {
        switch (self.*) {
            .unix => |*u| u.deinit(io),
            .tcp => |*t| t.deinit(io),
        }
    }

    fn ready(self: *const Server, io: std.Io) !bool {
        return switch (self.*) {
            .unix => |*u| (try sock_unix.wait(io, u.handle(), accept_wait_ms)).any(),
            .tcp => |*t| (try sock_ready.wait(io, t.socket.handle, accept_wait_ms)).any(),
        };
    }

    fn accept(self: *Server, io: std.Io) !std.Io.net.Stream {
        return switch (self.*) {
            .unix => |*u| u.accept(io),
            .tcp => |*t| t.accept(io),
        };
    }
};

/// Fail closed when binding a non-loopback TCP listener without a bearer token (RA8EMU-1496).
pub fn requireAuth(spec: Spec, auth_token: ?[]const u8) error{AuthTokenRequired}!void {
    switch (spec) {
        .unix => return,
        .tcp => |address| {
            if (isLoopback(address)) return;
            if (auth_token) |tok| if (tok.len > 0) return;
            return error.AuthTokenRequired;
        },
    }
}

/// Fail closed on non-loopback TCP unless either bearer token or `--auth-policy` is configured.
pub fn requireAuthOpts(spec: Spec, opts: ServeOptions) error{AuthTokenRequired}!void {
    if (opts.auth_policy != null) return;
    return requireAuth(spec, opts.auth_token);
}

/// Bind `spec` and answer multiplexed clients until a stop signal.
pub fn serve(
    io: std.Io,
    spec: Spec,
    context: *served.Context,
    buffers: loop.Buffers,
    opts: ServeOptions,
) !void {
    return serveMultiplexed(std.heap.page_allocator, io, spec, context, buffers, opts);
}

pub fn serveMultiplexed(
    allocator: std.mem.Allocator,
    io: std.Io,
    spec: Spec,
    context: *served.Context,
    buffers: loop.Buffers,
    opts: ServeOptions,
) !void {
    try requireAuthOpts(spec, opts);
    var server = try bindServer(io, spec);
    defer server.deinit(io);
    catchStops();
    switch (spec) {
        .unix => |path| std.debug.print("serve: listening on unix:{s}\n", .{path}),
        .tcp => std.debug.print("serve: listening on tcp:{f}\n", .{server.tcp.socket.address}),
    }
    const handle: mux.ServerHandle = switch (server) {
        .unix => |*u| .{ .unix = u },
        .tcp => |*t| .{ .tcp = t },
    };
    try mux.serve(
        allocator,
        io,
        handle,
        spec == .unix,
        context,
        buffers,
        .{
            .auth_token = opts.auth_token,
            .auth_policy = opts.auth_policy,
            .allow_hosts = opts.allow_hosts,
            .allow_legacy_query_token = opts.allow_legacy_query_token,
            .read_only = opts.read_only,
        },
        commitRecorder,
    );
}

pub fn serveManaged(io: std.Io, spec: Spec, service: *Service, opts: ServeOptions) !void {
    return serveWith(io, spec, null, .{ .rx = &.{}, .tx = &.{} }, service, opts);
}

fn bindServer(io: std.Io, spec: Spec) !Server {
    return switch (spec) {
        .unix => |path| .{ .unix = try sock_unix.Listener.bind(io, path) },
        .tcp => |*tcp| .{ .tcp = try tcp.listen(io, .{ .reuse_address = true }) },
    };
}

fn commitRecorder(active: *served.Context) !void {
    const session = active.session orelse return;
    const rec = session.persistent_recorder orelse return;
    if (active.worker) |w| w.acquire();
    defer if (active.worker) |w| w.release();
    try rec.maybeCommit(rec.now());
}

fn serveWith(
    io: std.Io,
    spec: Spec,
    context: ?*served.Context,
    buffers: loop.Buffers,
    service: ?*Service,
    opts: ServeOptions,
) !void {
    try requireAuthOpts(spec, opts);
    var server = try bindServer(io, spec);
    defer server.deinit(io);
    catchStops();
    switch (spec) {
        .unix => |path| std.debug.print("serve: listening on unix:{s}\n", .{path}),
        .tcp => std.debug.print("serve: listening on tcp:{f}\n", .{server.tcp.socket.address}),
    }
    while (!loop.stopping.load(.acquire)) {
        const active = if (service) |owner| &owner.active.?.context else context.?;
        try buffers.pump(active);
        try commitRecorder(active);
        if (!try server.ready(io)) continue;
        const client = server.accept(io) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        answerClient(io, spec, client, active, buffers, service, opts);
    }
}

/// SIGINT, SIGTERM, SIGHUP and SIGQUIT end the serve cleanly at the next idle
/// check, so the exit is 0 and a Unix socket path is removed. Windows
/// has no POSIX signals, so Ctrl+C, Ctrl+Break and console close do it there.
pub fn catchStops() void {
    if (builtin.os.tag == .windows) {
        _ = win32.SetConsoleCtrlHandler(onConsoleStop, .TRUE);
        return;
    }
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = onStop },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
    std.posix.sigaction(std.posix.SIG.HUP, &action, null);
    std.posix.sigaction(std.posix.SIG.QUIT, &action, null);
}

fn onStop(_: std.posix.SIG) callconv(.c) void {
    loop.stopping.store(true, .release);
}

fn onConsoleStop(_: win32.DWORD) callconv(.winapi) win32.BOOL {
    loop.stopping.store(true, .release);
    return .TRUE;
}

/// True when `address` is loopback, the only TCP listener that may serve
/// state files without --allow-state-files (RA8EMU-1175).
pub fn isLoopback(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |v| v.bytes[0] == 127,
        .ip6 => |v| std.mem.allEqual(u8, v.bytes[0..15], 0) and v.bytes[15] == 1,
    };
}

/// True when snapshot and restore may be served on `spec`: any Unix socket,
/// a loopback TCP listener, or a TCP listener the operator opened to state
/// files with --allow-state-files (RA8EMU-1175).
pub fn allowsState(spec: Spec, allow_state_files: bool) bool {
    return switch (spec) {
        .unix => true,
        .tcp => |address| allow_state_files or isLoopback(address),
    };
}

fn answerClient(
    io: std.Io,
    spec: Spec,
    client: std.Io.net.Stream,
    active: *served.Context,
    buffers: loop.Buffers,
    service: ?*Service,
    opts: ServeOptions,
) void {
    var connection = if (spec == .unix) Connection.fromUnix(io, client) else Connection.init(io, client);
    connection.expected_token = opts.auth_token;
    connection.auth_policy = opts.auth_policy;
    connection.policy = .{
        .allow_hosts = opts.allow_hosts,
        .allow_legacy_query_token = opts.allow_legacy_query_token,
    };
    defer connection.close();
    const link: loop.Link = if (spec == .unix and builtin.os.tag == .windows) .unix_socket else .socket;
    const done = if (service) |owner|
        loop.answerManaged(io, owner, connection.transport(), client.socket.handle, link)
    else
        loop.answer(io, active, connection.transport(), client.socket.handle, link, buffers);
    done catch |err| {
        std.debug.print("serve: client dropped: {s}\n", .{@errorName(err)});
    };
}

test "requireAuthOpts accepts non-loopback --listen when auth_policy is configured" {
    const spec = try Spec.parse("tcp:0.0.0.0:7000");
    try std.testing.expectError(error.AuthTokenRequired, requireAuthOpts(spec, .{}));
    const pf: auth_policy.PolicyFile = .{ .count = 1 };
    try requireAuthOpts(spec, .{ .auth_policy = &pf });
}
