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
pub const keepalive_frame: []const u8 = http_handlers.keepalive_frame;

pub const ServerConfig = struct {
    listen_address: std.Io.net.IpAddress = .{ .ip4 = .loopback(8765) },
    endpoint_path: []const u8 = "/mcp",
    public_url: ?[]const u8 = null,
    allowed_hosts: []const []const u8 = &.{},
    allowed_origins: []const []const u8 = &.{},
    sse_keepalive_ms: u64 = default_keepalive_ms,
    max_body_bytes: usize = 24 * 1024 * 1024,
    auth: http_auth.AuthConfig = .{},
    pool: http_session.PoolConfig = .{},
};

const ConnSlot = struct {
    thread: std.Thread,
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

    fn spawnConn(self: *HttpServer, stream: std.Io.net.Stream) void {
        const slot = self.gpa.create(ConnSlot) catch {
            stream.close(self.io);
            return;
        };
        slot.* = .{ .thread = undefined };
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
        self.workers_mutex.lockUncancelable(self.io);
        defer self.workers_mutex.unlock(self.io);
        self.workers.append(self.gpa, slot) catch |err| {
            std.log.debug("mcp-http: worker list append failed: {s}", .{@errorName(err)});
        };
    }

    fn reapFinishedWorkers(self: *HttpServer) void {
        var finished: std.ArrayList(*ConnSlot) = .empty;
        defer finished.deinit(self.gpa);
        self.workers_mutex.lockUncancelable(self.io);
        var i: usize = 0;
        while (i < self.workers.items.len) {
            if (self.workers.items[i].done.load(.acquire)) {
                finished.append(self.gpa, self.workers.swapRemove(i)) catch break;
            } else {
                i += 1;
            }
        }
        self.workers_mutex.unlock(self.io);
        for (finished.items) |slot| {
            slot.thread.join();
            self.gpa.destroy(slot);
        }
    }

    fn joinAllWorkers(self: *HttpServer) void {
        var list: std.ArrayList(*ConnSlot) = .empty;
        defer list.deinit(self.gpa);
        self.workers_mutex.lockUncancelable(self.io);
        while (self.workers.items.len > 0) {
            list.append(self.gpa, self.workers.pop().?) catch break;
        }
        self.workers_mutex.unlock(self.io);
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
        defer slot.done.store(true, .release);
        defer stream.close(self.io);
        self.handleConnection(stream);
    }

    fn handleConnection(self: *HttpServer, stream: std.Io.net.Stream) void {
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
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
        const hdrs = try http_security.extractHeaders(arena, request);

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
