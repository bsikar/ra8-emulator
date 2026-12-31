//! `serve --listen unix:PATH|tcp:[HOST]:PORT` (RA8EMU-736, hardened in RA8EMU-1503):
//! bind, then serve multiplexed or managed clients until SIGINT, SIGTERM, SIGHUP,
//! or SIGQUIT. An empty host or `localhost` binds 127.0.0.1; any other host must be
//! an IP literal. The bound address goes to stderr, and a Unix socket path is removed
//! on exit.
const builtin = @import("builtin");
const std = @import("std");

const heap = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

const auth_policy = @import("ra8_rpc").auth_policy;
const auth_rate = @import("auth_rate.zig");
const Connection = @import("ra8_rpc").ws_transport.Connection;
const loop = @import("loop.zig");
const mux = @import("mux.zig");
const observer_ctx = @import("observer_ctx.zig");
const served = @import("ra8_rpc").session.server;
const Service = @import("ra8_rpc").artifacts.service.Service;
const sock_ready = @import("ra8_host").sock.ready;
const sock_unix = @import("ra8_host").sock.unix;
const win32 = @import("ra8_host").win32;
const ws_handshake = @import("ra8_rpc").ws_handshake;
const ws_tickets = @import("ra8_rpc").ws_tickets;

/// How long the accept loop waits for a client before checking for a stop.
const accept_wait_ms = 20;

pub const ServeOptions = struct {
    auth_token: ?[]const u8 = null,
    auth_policy: ?*const auth_policy.PolicyFile = null,
    allow_hosts: []const []const u8 = &.{},
    read_only: bool = false,
    handshake_deadline_ns: i96 = mux.default_handshake_deadline_ns,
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
    return serveMultiplexed(heap, io, spec, context, buffers, opts);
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
    var auth_limiter: auth_rate.Limiter = .{};
    var tickets: ws_tickets.Store = .{};
    while (!loop.stopping.load(.acquire)) {
        const active = if (service) |owner| &owner.active.?.context else context.?;
        try buffers.pump(active);
        try commitRecorder(active);
        if (!try server.ready(io)) continue;
        const client = server.accept(io) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        if (spec != .unix and auth_limiter.isBanned(client.socket.address, now)) {
            var rejected = Connection.init(io, client);
            rejected.sendRawHttp(ws_handshake.too_many_requests_response);
            rejected.close();
            continue;
        }
        answerClient(io, spec, client, active, buffers, service, opts, &auth_limiter, &tickets);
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

fn waitHandshakeReady(io: std.Io, spec: Spec, fd: std.posix.fd_t, wait_ms: i32) bool {
    if (spec == .unix) {
        return (sock_unix.wait(io, fd, wait_ms) catch return false).any();
    }
    return (sock_ready.wait(io, fd, wait_ms) catch return false).any();
}

const HandshakeStep = enum { pending, ok, failed };

fn pollHandshakeStep(
    spec: Spec,
    connection: *Connection,
    peer_addr: std.Io.net.IpAddress,
    now: i96,
    auth_limiter: *auth_rate.Limiter,
) HandshakeStep {
    const done = connection.pollDetect() catch {
        if (connection.auth_failed and spec != .unix) auth_limiter.recordFailure(peer_addr, now);
        return .failed;
    };
    if (!done) return .pending;
    if (spec != .unix) auth_limiter.recordSuccess(peer_addr);
    return .ok;
}

fn completeHandshake(
    io: std.Io,
    spec: Spec,
    connection: *Connection,
    fd: std.posix.fd_t,
    peer_addr: std.Io.net.IpAddress,
    deadline_ns: i96,
    auth_limiter: *auth_rate.Limiter,
) bool {
    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    const link: loop.Link = if (spec == .unix and builtin.os.tag == .windows) .unix_socket else .socket;
    while (!loop.stopping.load(.acquire)) {
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        const elapsed = now - start_ns;
        if (elapsed >= deadline_ns) return false;
        switch (pollHandshakeStep(spec, connection, peer_addr, now, auth_limiter)) {
            .ok => return true,
            .failed => return false,
            .pending => {},
        }
        if (loop.closedNow(io, fd, link) catch true) return false;
        const rem_ms = @max(@as(i96, 1), @divTrunc(deadline_ns - elapsed, std.time.ns_per_ms));
        _ = waitHandshakeReady(io, spec, fd, @intCast(@min(rem_ms, @as(i96, accept_wait_ms))));
    }
    return false;
}

fn answerClient(
    io: std.Io,
    spec: Spec,
    client: std.Io.net.Stream,
    active: *served.Context,
    buffers: loop.Buffers,
    service: ?*Service,
    opts: ServeOptions,
    auth_limiter: *auth_rate.Limiter,
    tickets: *ws_tickets.Store,
) void {
    var connection = if (spec == .unix) Connection.fromUnix(io, client) else Connection.init(io, client);
    connection.expected_token = opts.auth_token;
    connection.auth_policy = opts.auth_policy;
    connection.policy = .{
        .allow_hosts = opts.allow_hosts,
    };
    connection.tickets = tickets;
    defer connection.close();
    const deadline_ns = if (opts.handshake_deadline_ns > 0)
        opts.handshake_deadline_ns
    else
        mux.default_handshake_deadline_ns;
    if (!completeHandshake(
        io,
        spec,
        &connection,
        client.socket.handle,
        client.socket.address,
        deadline_ns,
        auth_limiter,
    )) return;
    const effective_ro = opts.read_only or connection.granted_role != .controller or connection.wants_observer;
    active.read_only = effective_ro;
    observer_ctx.applyControllerPrincipal(active, connection.authenticated_principal);
    defer {
        const current = if (service) |owner| &owner.active.?.context else active;
        current.read_only = opts.read_only;
        observer_ctx.applyControllerPrincipal(current, null);
    }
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

test "managed answerClient enforces handshake deadline, auth_limiter, principal binding, and read_only" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const spec: Spec = .{ .tcp = listener.socket.address };

    const policy_json =
        "{\"tokens\":[{\"id\":\"obs1\"," ++
        "\"token_sha256\":\"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824\"," ++
        "\"principal\":\"obs-client\",\"kind\":\"mcp_observer\"}]}";
    const pf = try auth_policy.PolicyFile.parseJson(std.testing.allocator, policy_json);

    var limiter: auth_rate.Limiter = .{};
    // 1. Silent TCP peer must time out at handshake_deadline_ns rather than hanging forever.
    {
        var silent = try Connection.tcp(io, listener.socket.address);
        defer silent.close();
        try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
        const server_stream = try listener.accept(io);
        var conn = Connection.init(io, server_stream);
        conn.auth_policy = &pf;
        defer conn.close();
        try std.testing.expect(!completeHandshake(
            io,
            spec,
            &conn,
            server_stream.socket.handle,
            server_stream.socket.address,
            60 * std.time.ns_per_ms,
            &limiter,
        ));
    }

    // 2. Repeated bad tokens record failures in auth_limiter and trigger IP ban.
    const bad_req =
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Authorization: Bearer wrong\r\n\r\n";
    var last_peer: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    for (0..auth_rate.max_failures) |_| {
        var client = try Connection.tcp(io, listener.socket.address);
        defer client.close();
        try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
        const server_stream = try listener.accept(io);
        last_peer = server_stream.socket.address;
        var conn = Connection.init(io, server_stream);
        conn.auth_policy = &pf;
        defer conn.close();
        try sock_ready.sendAll(io, client.stream.socket.handle, bad_req, 1000);
        try std.testing.expect(!completeHandshake(
            io,
            spec,
            &conn,
            server_stream.socket.handle,
            server_stream.socket.address,
            500 * std.time.ns_per_ms,
            &limiter,
        ));
    }
    try std.testing.expect(limiter.isBanned(last_peer, std.Io.Clock.awake.now(io).nanoseconds));

    // 3. Valid policy token ("hello") populates authenticated_principal as mcp_observer.
    var fresh_limiter: auth_rate.Limiter = .{};
    var ok_client = try Connection.tcp(io, listener.socket.address);
    defer ok_client.close();
    try std.testing.expect((try sock_ready.wait(io, listener.socket.handle, 1000)).any());
    const ok_stream = try listener.accept(io);
    var ok_conn = Connection.init(io, ok_stream);
    ok_conn.auth_policy = &pf;
    defer ok_conn.close();
    const ok_req =
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Authorization: Bearer hello\r\n\r\n";
    try sock_ready.sendAll(io, ok_client.stream.socket.handle, ok_req, 1000);
    try std.testing.expect(completeHandshake(
        io,
        spec,
        &ok_conn,
        ok_stream.socket.handle,
        ok_stream.socket.address,
        500 * std.time.ns_per_ms,
        &fresh_limiter,
    ));
    try std.testing.expect(ok_conn.authenticated_principal != null);
    try std.testing.expectEqualStrings("obs-client", ok_conn.authenticated_principal.?.id);
    try std.testing.expect(!ok_conn.authenticated_principal.?.effectiveCaps().emu_state_mutate);
}
