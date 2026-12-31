//! Mode 3 Hosted Streamable HTTP MCP server (`ra8_emulator serve --mcp-http`, `RA8EMU-1509`).
//!
//! Co-hosts `POST`/`GET`/`DELETE /mcp` and unauthenticated RFC 9728
//! `GET /.well-known/oauth-protected-resource` with Cloudflare orange-cloud
//! SSE hygiene (`: keepalive\n\n`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`).
const http_auth = @import("http_auth.zig");
const http_handlers = @import("http_handlers.zig");
const http_security = @import("http_security.zig");
const http_session = @import("http_session.zig");
const mcp = @import("mcp");
const std = @import("std");

pub const default_keepalive_ms: u64 = 20_000;
pub const default_max_connections: usize = 64;
pub const default_read_timeout_ms: u32 = 15_000;
pub const default_write_timeout_ms: u32 = 10_000;
pub const keepalive_frame: []const u8 = http_handlers.keepalive_frame;

pub const ServerConfig = struct {
    listen_address: std.Io.net.IpAddress = .{ .ip4 = .loopback(8765) },
    endpoint_path: []const u8 = "/mcp",
    public_url: ?[]const u8 = null,
    allowed_hosts: []const []const u8 = &.{},
    allowed_origins: []const []const u8 = &.{},
    sse_keepalive_ms: u64 = default_keepalive_ms,
    read_timeout_ms: u32 = default_read_timeout_ms,
    write_timeout_ms: u32 = default_write_timeout_ms,
    max_body_bytes: usize = 24 * 1024 * 1024,
    max_connections: usize = default_max_connections,
    auth: http_auth.AuthConfig = .{},
    pool: http_session.PoolConfig = .{},
};

const ConnSlot = struct {
    thread: std.Thread,
    handle: std.Io.net.Socket.Handle,
    socket_open: bool = true,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

const ConnArgs = struct {
    server: *HttpServer,
    stream: std.Io.net.Stream,
    slot: *ConnSlot,
};

pub const HttpServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    config: ServerConfig,
    authenticator: http_auth.Authenticator,
    pool: http_session.SessionPool,
    net_server: std.Io.net.Server,
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    workers_mutex: std.Io.Mutex = .init,
    workers: std.ArrayList(*ConnSlot) = .empty,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: ServerConfig) !*HttpServer {
        if (!http_security.isLoopbackAddress(config.listen_address) and !config.auth.isAuthConfigured()) {
            return error.AuthRequiredForNonLoopback;
        }
        var auth = try http_auth.Authenticator.init(gpa, io, config.auth);
        errdefer auth.deinit();

        const net_server = try config.listen_address.listen(io, .{ .reuse_address = true });
        errdefer {
            var ns = net_server;
            ns.deinit(io);
        }

        const self = try gpa.create(HttpServer);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .authenticator = auth,
            .pool = http_session.SessionPool.init(gpa, io, config.pool),
            .net_server = net_server,
        };
        return self;
    }

    pub fn boundPort(self: *const HttpServer) u16 {
        return self.net_server.socket.address.getPort();
    }

    pub fn stop(self: *HttpServer) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        self.pool.closeAll();
        self.shutdownActiveSockets();
        const wake_addr: std.Io.net.IpAddress = switch (self.net_server.socket.address) {
            .ip4 => |v4| .{ .ip4 = .loopback(v4.port) },
            .ip6 => |v6| .{ .ip6 = .loopback(v6.port) },
        };
        if (wake_addr.connect(self.io, .{ .mode = .stream })) |conn| {
            conn.close(self.io);
        } else |err| {
            std.log.debug("mcp-http: stop self-connect wake ignored: {s}", .{@errorName(err)});
        }
    }

    pub fn deinit(self: *HttpServer) void {
        self.stop();
        self.joinAllWorkers();
        self.pool.deinit();
        self.authenticator.deinit();
        self.net_server.deinit(self.io);
        self.workers.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn serve(self: *HttpServer) !void {
        while (!self.stopping.load(.acquire)) {
            self.reapFinishedWorkers();
            const stream = self.net_server.accept(self.io) catch |err| {
                if (self.stopping.load(.acquire)) break;
                return err;
            };
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.spawnConn(stream);
        }
        self.joinAllWorkers();
    }

    fn effectiveMaxConnections(self: *const HttpServer) usize {
        return if (self.config.max_connections == 0) default_max_connections else self.config.max_connections;
    }

    fn spawnConn(self: *HttpServer, stream: std.Io.net.Stream) void {
        const limit = self.effectiveMaxConnections();
        var reaped = false;
        while (true) {
            self.workers_mutex.lockUncancelable(self.io);
            if (self.stopping.load(.acquire)) {
                self.workers_mutex.unlock(self.io);
                stream.close(self.io);
                return;
            }
            if (self.workers.items.len >= limit) {
                self.workers_mutex.unlock(self.io);
                if (!reaped) {
                    reaped = true;
                    self.reapFinishedWorkers();
                    continue;
                }
                std.log.debug("mcp-http: max_connections ({d}) reached; rejecting connection", .{limit});
                stream.close(self.io);
                return;
            }
            self.launchWorkerLocked(stream);
            return;
        }
    }

    fn launchWorkerLocked(self: *HttpServer, stream: std.Io.net.Stream) void {
        defer self.workers_mutex.unlock(self.io);
        self.workers.ensureUnusedCapacity(self.gpa, 1) catch {
            stream.close(self.io);
            return;
        };
        const slot = self.gpa.create(ConnSlot) catch {
            stream.close(self.io);
            return;
        };
        slot.* = .{ .thread = undefined, .handle = stream.socket.handle, .socket_open = true };
        const args = self.gpa.create(ConnArgs) catch {
            self.gpa.destroy(slot);
            stream.close(self.io);
            return;
        };
        args.* = .{ .server = self, .stream = stream, .slot = slot };
        slot.thread = std.Thread.spawn(.{}, connThreadMain, .{args}) catch {
            self.gpa.destroy(args);
            self.gpa.destroy(slot);
            stream.close(self.io);
            return;
        };
        self.workers.appendAssumeCapacity(slot);
    }

    fn reapFinishedWorkers(self: *HttpServer) void {
        while (true) {
            const done_slot: ?*ConnSlot = blk: {
                self.workers_mutex.lockUncancelable(self.io);
                defer self.workers_mutex.unlock(self.io);
                for (self.workers.items, 0..) |slot, i| {
                    if (slot.done.load(.acquire)) {
                        break :blk self.workers.swapRemove(i);
                    }
                }
                break :blk null;
            };
            const slot = done_slot orelse break;
            slot.thread.join();
            self.gpa.destroy(slot);
        }
    }

    fn shutdownActiveSockets(self: *HttpServer) void {
        self.workers_mutex.lockUncancelable(self.io);
        defer self.workers_mutex.unlock(self.io);
        for (self.workers.items) |slot| {
            if (slot.socket_open) http_security.shutdownSocket(slot.handle);
        }
    }

    fn joinAllWorkers(self: *HttpServer) void {
        self.workers_mutex.lockUncancelable(self.io);
        var list = self.workers;
        self.workers = .empty;
        self.workers_mutex.unlock(self.io);
        defer list.deinit(self.gpa);
        for (list.items) |slot| {
            slot.thread.join();
            self.gpa.destroy(slot);
        }
    }

    fn connThreadMain(args: *ConnArgs) void {
        const self = args.server;
        const stream = args.stream;
        const slot = args.slot;
        self.gpa.destroy(args);
        defer {
            self.workers_mutex.lockUncancelable(self.io);
            slot.socket_open = false;
            self.workers_mutex.unlock(self.io);
            stream.close(self.io);
            slot.done.store(true, .release);
        }
        const write_ms = if (self.config.write_timeout_ms == 0)
            default_write_timeout_ms
        else
            self.config.write_timeout_ms;
        http_security.setSocketWriteTimeout(stream.socket.handle, write_ms);
        self.handleConnection(stream);
    }

    fn handleConnection(self: *HttpServer, stream: std.Io.net.Stream) void {
        const read_ms = if (self.config.read_timeout_ms == 0) default_read_timeout_ms else self.config.read_timeout_ms;
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(@as(i64, read_ms)));
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var sr = http_security.DeadlineReader.init(self.io, stream, &self.stopping, deadline, &rbuf);
        var sw = stream.writer(self.io, &wbuf);
        var http_srv = std.http.Server.init(&sr.interface, &sw.interface);

        var req = http_srv.receiveHead() catch return;
        _ = self.handleHttpRequest(&req) catch |err| {
            std.log.debug("mcp-http: request error: {s}", .{@errorName(err)});
        };
    }

    pub fn handleHttpRequest(self: *HttpServer, request: *std.http.Server.Request) !bool {
        var req_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer req_arena.deinit();
        const arena = req_arena.allocator();
        const hdrs = http_security.extractHeaders(arena, request) catch |err| switch (err) {
            error.DuplicateSecurityHeader => return try http_security.sendSimple(
                request,
                .bad_request,
                "{\"error\":\"duplicate security header\"}",
            ),
            else => return err,
        };

        if (http_security.hasQueryTokenParam(hdrs.target)) {
            return try http_security.sendSimple(
                request,
                .bad_request,
                "{\"error\":\"token query parameter forbidden; use Authorization header\"}",
            );
        }
        switch (http_security.validateHost(
            hdrs.host,
            hdrs.version,
            self.config.allowed_hosts,
            self.config.public_url,
        )) {
            .ok => {},
            .missing => return try http_security.sendSimple(request, .bad_request, "{\"error\":\"missing Host\"}"),
            .forbidden => return try http_security.sendSimple(
                request,
                .misdirected_request,
                "{\"error\":\"invalid Host header\"}",
            ),
        }

        const path = http_security.stripQuery(hdrs.target);
        if (std.mem.eql(u8, path, http_auth.well_known_path)) {
            return try self.handleWellKnown(request, hdrs, arena);
        }
        if (!std.mem.eql(u8, path, self.config.endpoint_path)) {
            return try http_security.sendSimple(request, .not_found, "{\"error\":\"not found\"}");
        }
        return try self.handleProtectedMcp(request, hdrs, arena);
    }

    fn handleWellKnown(
        self: *HttpServer,
        request: *std.http.Server.Request,
        hdrs: http_security.ExtractedHeaders,
        arena: std.mem.Allocator,
    ) !bool {
        if (hdrs.method != .GET) {
            return try http_security.sendSimple(request, .method_not_allowed, "{\"error\":\"GET required\"}");
        }
        const body = try self.authenticator.buildMetadataJson(arena, hdrs.host orelse "127.0.0.1");
        try request.respond(body, .{
            .status = .ok,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "application/json" },
                .{ .name = "cache-control", .value = "no-store" },
            },
        });
        return false;
    }

    fn handleProtectedMcp(
        self: *HttpServer,
        request: *std.http.Server.Request,
        hdrs: http_security.ExtractedHeaders,
        arena: std.mem.Allocator,
    ) !bool {
        if (!http_security.validateOrigin(hdrs.origin, self.config.allowed_origins, self.config.public_url)) {
            return try http_security.sendSimple(request, .forbidden, "{\"error\":\"invalid Origin header\"}");
        }
        if (hdrs.sec_fetch_site) |sfs| {
            if (std.ascii.eqlIgnoreCase(sfs, "cross-site")) {
                return try http_security.sendSimple(request, .forbidden, "{\"error\":\"cross-site rejected\"}");
            }
        }
        if (hdrs.protocol_version) |pv| {
            if (!mcp.protocol.isSupportedProtocolVersion(pv)) {
                return try http_security.sendSimple(
                    request,
                    .bad_request,
                    "{\"error\":\"unsupported MCP-Protocol-Version\"}",
                );
            }
        }

        const outcome = try self.authenticator.authenticate(arena, self.io, hdrs.authorization);
        const principal = switch (outcome) {
            .ok => |p| p,
            .unauthorized => |reason| {
                var www_buf: [640]u8 = undefined;
                const www = self.authenticator.formatWwwAuth(
                    &www_buf,
                    hdrs.host orelse "127.0.0.1",
                ) catch "Bearer realm=\"ra8-mcp\"";
                return try http_security.sendUnauthorized(request, www, reason);
            },
            .forbidden => return try http_security.sendSimple(request, .forbidden, "{\"error\":\"forbidden\"}"),
        };

        const hctx: http_handlers.HandlerCtx = .{
            .gpa = self.gpa,
            .io = self.io,
            .pool = &self.pool,
            .stopping = &self.stopping,
            .sse_keepalive_ms = self.config.sse_keepalive_ms,
            .max_body_bytes = self.config.max_body_bytes,
            .rate_limit_per_min = self.config.pool.rate_limit_per_min,
        };
        return switch (hdrs.method) {
            .POST => try http_handlers.handlePost(hctx, request, hdrs, arena, principal),
            .GET => try http_handlers.handleGetSse(hctx, request, hdrs, principal.sub),
            .DELETE => try http_handlers.handleDelete(hctx, request, hdrs, principal.sub),
            else => try http_security.sendSimple(request, .method_not_allowed, "{\"error\":\"method not allowed\"}"),
        };
    }
};

test "HttpServer refuses non-loopback bind without auth configured" {
    const addr = try std.Io.net.IpAddress.parse("0.0.0.0", 0);
    try std.testing.expectError(
        error.AuthRequiredForNonLoopback,
        HttpServer.init(std.testing.allocator, std.testing.io, .{ .listen_address = addr }),
    );
}

test "HttpServer enforces max_connections cap and reaps finished workers without leaking" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const srv = try HttpServer.init(gpa, io, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .max_connections = 1,
    });
    defer srv.deinit();

    const port = srv.boundPort();
    const ServeRunner = struct {
        fn run(server: *HttpServer) void {
            server.serve() catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, ServeRunner.run, .{srv});
    defer {
        srv.stop();
        th.join();
    }

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    // Hold the single allowed worker slot with an idle connection.
    const held = try addr.connect(io, .{ .mode = .stream });
    var held_open = true;
    defer if (held_open) held.close(io);

    // Wait briefly for accept() to assign the worker slot.
    var waited: usize = 0;
    while (waited < 200) : (waited += 1) {
        srv.workers_mutex.lockUncancelable(io);
        const n = srv.workers.items.len;
        srv.workers_mutex.unlock(io);
        if (n == 1) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), blk: {
        srv.workers_mutex.lockUncancelable(io);
        defer srv.workers_mutex.unlock(io);
        break :blk srv.workers.items.len;
    });

    // A second concurrent connection must be rejected (closed immediately) without spawning a second worker.
    const rejected = try addr.connect(io, .{ .mode = .stream });
    defer rejected.close(io);
    var rbuf: [64]u8 = undefined;
    var sr = rejected.reader(io, &rbuf);
    const eof_seen = if (sr.interface.peekGreedy(1)) |_| false else |err| err == error.EndOfStream or err == error.ReadFailed;
    try std.testing.expect(eof_seen);

    // Release the held connection and verify a subsequent HTTP request succeeds after reaping.
    held.close(io);
    held_open = false;
    var ready = false;
    for (0..40) |_| {
        const probe = try addr.connect(io, .{ .mode = .stream });
        defer probe.close(io);
        var pwbuf: [256]u8 = undefined;
        var sw = probe.writer(io, &pwbuf);
        sw.interface.print(
            "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n",
            .{port},
        ) catch continue;
        sw.interface.flush() catch continue;
        var prbuf: [512]u8 = undefined;
        var pr = probe.reader(io, &prbuf);
        const head = pr.interface.peekGreedy(1) catch {
            try io.sleep(.fromMilliseconds(10), .awake);
            continue;
        };
        if (std.mem.indexOf(u8, head, "200 OK") != null) {
            ready = true;
            break;
        }
    }
    try std.testing.expect(ready);
}

test "HttpServer times out idle connections, unblocks stop(), and rejects HTTP/1.0 no-Host and dup headers" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const srv = try HttpServer.init(gpa, io, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .max_connections = 1,
        .read_timeout_ms = 120,
        .write_timeout_ms = 500,
    });
    defer srv.deinit();

    const port = srv.boundPort();
    const ServeRunner = struct {
        fn run(server: *HttpServer) void {
            server.serve() catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, ServeRunner.run, .{srv});
    defer {
        srv.stop();
        th.join();
    }

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };

    // 1. Idle connection must time out and free the single slot without client closing.
    const idle = try addr.connect(io, .{ .mode = .stream });
    defer idle.close(io);
    try io.sleep(.fromMilliseconds(260), .awake);

    // 2. HTTP/1.0 without Host must return 400 Bad Request (RA8EMU-1634).
    {
        const s = try addr.connect(io, .{ .mode = .stream });
        defer s.close(io);
        var wbuf: [256]u8 = undefined;
        var sw = s.writer(io, &wbuf);
        try sw.interface.writeAll("GET /.well-known/oauth-protected-resource HTTP/1.0\r\n\r\n");
        try sw.interface.flush();
        var rbuf: [512]u8 = undefined;
        var sr = s.reader(io, &rbuf);
        const head = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, head, "400 Bad Request") != null);
    }

    // 3. Duplicate Host / Authorization headers must return 400 Bad Request (RA8EMU-1634).
    {
        const s = try addr.connect(io, .{ .mode = .stream });
        defer s.close(io);
        var wbuf: [256]u8 = undefined;
        var sw = s.writer(io, &wbuf);
        try sw.interface.print(
            "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nHost: evil.example\r\nConnection: close\r\n\r\n",
            .{port},
        );
        try sw.interface.flush();
        var rbuf: [512]u8 = undefined;
        var sr = s.reader(io, &rbuf);
        const head = try sr.interface.peekGreedy(1);
        try std.testing.expect(std.mem.indexOf(u8, head, "400 Bad Request") != null);
    }

    // 4. Keep an idle socket open during stop(): stop() must shut it down so th.join() does not hang.
    const linger = try addr.connect(io, .{ .mode = .stream });
    defer linger.close(io);
    try io.sleep(.fromMilliseconds(20), .awake);
}
