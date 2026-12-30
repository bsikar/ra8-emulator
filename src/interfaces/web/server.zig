//! Zero-dependency HTTP/1.1 + SSE server for the RA8 `--web` workbench
//! (`ra8.web.server`, RA8EMU-1607).
//!
//! Exposes a standalone `SessionHandle` vtable interface with dynamic panel
//! geometry so the HTTP layer can be unit- and loopback-tested independently
//! or wired to any `WebSession`.
const std = @import("std");

const http = @import("http.zig");
const http_io = @import("http_io.zig");
const http_security = @import("http_security.zig");
const routes = @import("http_routes.zig");

pub const default_bind = "127.0.0.1";
pub const default_port: u16 = 8080;
pub const max_sd_bytes: u64 = 32 * 1024 * 1024;
pub const sd_stream_chunk_bytes: usize = 64 * 1024;

pub const PanelDims = http.PanelDims;
pub const ElfSlot = http.ElfSlot;
pub const TouchAction = http.TouchAction;
pub const TouchRequest = http.TouchRequest;
pub const FrameResult = http.FrameResult;
pub const AudioChunk = http.AudioChunk;
pub const EventState = http.EventState;
pub const SessionError = http.SessionError;
pub const StreamReadError = http.StreamReadError;
pub const StreamReadFn = http.StreamReadFn;
pub const csp_header_value = http_io.csp_header_value;
pub const auth_cookie_name = http.auth_cookie_name;

pub const UploadSdStreamFn = *const fn (
    ctx: *anyopaque,
    rel_path: []const u8,
    content_len: u64,
    reader_ctx: *anyopaque,
    read_fn: StreamReadFn,
) SessionError!void;

pub const SessionVTable = struct {
    statusJson: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) SessionError![]u8,
    framePng: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator, after_gen: ?u64) SessionError!FrameResult,
    touch: *const fn (ctx: *anyopaque, req: TouchRequest) SessionError!void,
    control: *const fn (ctx: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) SessionError![]const u8,
    loadElf: *const fn (
        ctx: *anyopaque,
        slot: ElfSlot,
        name: []const u8,
        bytes: []const u8,
        reboot_now: bool,
    ) SessionError!void,
    uploadSd: *const fn (ctx: *anyopaque, rel_path: []const u8, bytes: []const u8) SessionError!void,
    uploadSdStream: ?UploadSdStreamFn = null,
    maxSdBytes: ?*const fn (ctx: *anyopaque) u64 = null,
    panelDims: ?*const fn (ctx: *anyopaque) PanelDims = null,
    listSdJson: *const fn (ctx: *anyopaque, gpa: std.mem.Allocator) SessionError![]u8,
    reboot: *const fn (ctx: *anyopaque) SessionError!void,
    setPaused: *const fn (ctx: *anyopaque, paused: bool) SessionError!void,
    readAudio: *const fn (ctx: *anyopaque, since_seq: u64, out_pcm: []i16) SessionError!AudioChunk,
    eventState: *const fn (ctx: *anyopaque) EventState,
};

pub const SessionHandle = struct {
    ctx: *anyopaque,
    vtable: *const SessionVTable,

    pub fn statusJson(self: SessionHandle, gpa: std.mem.Allocator) SessionError![]u8 {
        return self.vtable.statusJson(self.ctx, gpa);
    }

    pub fn framePng(self: SessionHandle, gpa: std.mem.Allocator, after_gen: ?u64) SessionError!FrameResult {
        return self.vtable.framePng(self.ctx, gpa, after_gen);
    }

    pub fn touch(self: SessionHandle, req: TouchRequest) SessionError!void {
        return self.vtable.touch(self.ctx, req);
    }

    pub fn control(self: SessionHandle, cmd: []const u8, arg: []const u8, out_buf: []u8) SessionError![]const u8 {
        return self.vtable.control(self.ctx, cmd, arg, out_buf);
    }

    pub fn loadElf(
        self: SessionHandle,
        slot: ElfSlot,
        name: []const u8,
        bytes: []const u8,
        reboot_now: bool,
    ) SessionError!void {
        return self.vtable.loadElf(self.ctx, slot, name, bytes, reboot_now);
    }

    pub fn uploadSd(self: SessionHandle, rel_path: []const u8, bytes: []const u8) SessionError!void {
        return self.vtable.uploadSd(self.ctx, rel_path, bytes);
    }

    pub fn maxSdBytes(self: SessionHandle) ?u64 {
        return if (self.vtable.maxSdBytes) |f| f(self.ctx) else null;
    }

    pub fn panelDims(self: SessionHandle) PanelDims {
        return if (self.vtable.panelDims) |f| f(self.ctx) else .{};
    }

    pub fn listSdJson(self: SessionHandle, gpa: std.mem.Allocator) SessionError![]u8 {
        return self.vtable.listSdJson(self.ctx, gpa);
    }

    pub fn reboot(self: SessionHandle) SessionError!void {
        return self.vtable.reboot(self.ctx);
    }

    pub fn setPaused(self: SessionHandle, paused: bool) SessionError!void {
        return self.vtable.setPaused(self.ctx, paused);
    }

    pub fn readAudio(self: SessionHandle, since_seq: u64, out_pcm: []i16) SessionError!AudioChunk {
        return self.vtable.readAudio(self.ctx, since_seq, out_pcm);
    }

    pub fn eventState(self: SessionHandle) EventState {
        return self.vtable.eventState(self.ctx);
    }
};

pub const Config = struct {
    bind: []const u8 = default_bind,
    port: u16 = default_port,
    ui_html: []const u8,
    auth_token: ?[]const u8 = null,
    allowed_hosts: []const []const u8 = &.{},
    allowed_origins: []const []const u8 = &.{},
    sse_poll_ms: u32 = 50,
    sse_keepalive_ms: u32 = 15_000,
    read_timeout_ms: u32 = 15_000,
    write_timeout_ms: u32 = 5_000,
    max_concurrent_conns: u32 = 32,
    max_sse_conns: u32 = 8,
    max_sd_bytes: u64 = max_sd_bytes,
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    config: Config,
    session: SessionHandle,
    listener: std.Io.net.Server,
    bound_addr: std.Io.net.IpAddress,
    stopping: std.atomic.Value(bool) = .init(false),
    active_conns: std.atomic.Value(u32) = .init(0),
    active_sse_conns: std.atomic.Value(u32) = .init(0),
    active_workers: std.atomic.Value(u32) = .init(0),

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: Config, session: SessionHandle) !Server {
        if (config.auth_token) |tok| {
            if (!http.isSafeToken(tok)) return error.InvalidAuthToken;
        }
        const bind_addr = try std.Io.net.IpAddress.parse(config.bind, config.port);
        if (!http_security.isLoopbackAddress(bind_addr)) {
            const has_tok = if (config.auth_token) |t| t.len > 0 else false;
            if (!has_tok) return error.AuthRequiredForNonLoopback;
        }
        var listener = try bind_addr.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        return .{
            .gpa = gpa,
            .io = io,
            .config = config,
            .session = session,
            .listener = listener,
            .bound_addr = listener.socket.address,
        };
    }

    pub fn port(self: *const Server) u16 {
        return self.bound_addr.getPort();
    }

    pub fn deinit(self: *Server) void {
        self.listener.deinit(self.io);
    }

    pub fn stop(self: *Server) void {
        if (self.stopping.swap(true, .acq_rel)) return;
        const wake_addr = http_io.wakeupAddress(self.bound_addr);
        if (wake_addr.connect(self.io, .{ .mode = .stream })) |s| {
            s.close(self.io);
        } else |err| {
            std.log.debug("web server stop wakeup connect: {s}", .{@errorName(err)});
        }
    }

    pub fn run(self: *Server) !void {
        while (!self.stopping.load(.acquire)) {
            const stream = self.acceptNext() orelse break;
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.dispatchStream(stream);
        }
        while (self.active_workers.load(.acquire) != 0) {
            self.sleepMs(2);
        }
    }

    fn acceptNext(self: *Server) ?std.Io.net.Stream {
        while (!self.stopping.load(.acquire)) {
            const stream = self.listener.accept(self.io) catch |err| {
                if (err == error.ConnectionAborted) continue;
                self.logAcceptError(err);
                return null;
            };
            return stream;
        }
        return null;
    }

    fn logAcceptError(self: *const Server, err: anyerror) void {
        if (err == error.SocketNotListening or err == error.Canceled) return;
        if (!self.stopping.load(.acquire)) {
            std.log.warn("web server accept error: {s}", .{@errorName(err)});
        }
    }

    fn dispatchStream(self: *Server, stream: std.Io.net.Stream) void {
        const limit = if (self.config.max_concurrent_conns == 0) 32 else self.config.max_concurrent_conns;
        if (self.active_conns.fetchAdd(1, .acq_rel) >= limit) {
            _ = self.active_conns.fetchSub(1, .acq_rel);
            http_io.sendJson(self.io, stream, 503, "Service Unavailable", "", "{\"error\":\"server busy\"}");
            stream.close(self.io);
            return;
        }
        _ = self.active_workers.fetchAdd(1, .acq_rel);
        const t = std.Thread.spawn(.{}, handleConnThread, .{ self, stream }) catch {
            self.handleConnection(stream);
            _ = self.active_workers.fetchSub(1, .acq_rel);
            return;
        };
        t.detach();
    }

    fn handleConnThread(self: *Server, stream: std.Io.net.Stream) void {
        defer _ = self.active_workers.fetchSub(1, .acq_rel);
        self.handleConnection(stream);
    }

    pub fn sleepMs(self: *const Server, ms: u32) void {
        const d: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(@as(i64, ms)), .clock = .awake };
        d.sleep(self.io) catch |err| std.log.debug("web server sleep interrupted: {s}", .{@errorName(err)});
    }

    fn handleConnection(self: *Server, stream: std.Io.net.Stream) void {
        var holds_general_slot = true;
        defer if (holds_general_slot) {
            _ = self.active_conns.fetchSub(1, .acq_rel);
        };
        defer stream.close(self.io);

        const timeout_ms = if (self.config.read_timeout_ms == 0) 15_000 else self.config.read_timeout_ms;
        const write_timeout_ms = if (self.config.write_timeout_ms == 0) 5_000 else self.config.write_timeout_ms;
        http_io.setSocketTimeouts(stream, timeout_ms +| 1000, write_timeout_ms);
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(@as(i64, timeout_ms)));

        var rbuf: [sd_stream_chunk_bytes]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var head_buf: std.ArrayList(u8) = .empty;
        defer head_buf.deinit(self.gpa);

        const guard: http_io.ReadGuard = .{
            .io = self.io,
            .stream = stream,
            .stopping = &self.stopping,
            .deadline = deadline,
        };
        const sep = http_io.readHeaderBlock(self.gpa, guard, &sr.interface, &head_buf) catch |err| {
            self.replyHeadReadError(stream, err);
            return;
        };
        const req = http.parseRequestHead(head_buf.items[0..sep]) catch |err| {
            self.replyHeadParseError(stream, err);
            return;
        };
        var ctx: routes.ConnCtx = .{
            .server = self,
            .stream = stream,
            .reader = &sr.interface,
            .req = &req,
            .body_prefix = head_buf.items[sep + 4 ..],
            .read_deadline = deadline,
            .holds_general_slot = &holds_general_slot,
        };
        ctx.dispatch();
    }

    fn replyHeadReadError(self: *const Server, stream: std.Io.net.Stream, err: anytype) void {
        if (err == error.ReadTimeout) {
            if (!self.stopping.load(.acquire)) {
                http_io.sendErr(self.io, stream, 408, "Request Timeout", "request read timeout");
            }
        } else if (err != error.EmptyConnection) {
            const msg = if (err == error.HeaderTooLarge) "request headers too large" else "malformed http request";
            http_io.sendErr(self.io, stream, 400, "Bad Request", msg);
        }
    }

    fn replyHeadParseError(self: *const Server, stream: std.Io.net.Stream, err: http.ParseHeadError) void {
        const msg = switch (err) {
            error.UnsupportedTransferEncoding => "transfer-encoding not supported",
            error.DuplicateContentLength => "duplicate content-length",
            error.DuplicateSecurityHeader => "duplicate security header",
            error.InvalidContentLength => "invalid content-length",
            error.TooManyHeaders => "too many headers",
            else => "malformed http request",
        };
        http_io.sendErr(self.io, stream, 400, "Bad Request", msg);
    }
};

pub fn serve(gpa: std.mem.Allocator, io: std.Io, config: Config, session: SessionHandle) !void {
    var server = try Server.init(gpa, io, config, session);
    defer server.deinit();
    try server.run();
}

test "server enforces auth, CSP, dynamic X-Frame-* headers, SSE isolation, audio, and clean shutdown" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const Stub = struct {
        last_cmd: [64]u8 = @splat(0),
        last_cmd_len: usize = 0,

        fn handle(self: *@This()) SessionHandle {
            return .{ .ctx = self, .vtable = &vtable };
        }
        fn statusJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"board\":\"test\",\"panel\":{\"width\":320,\"height\":240}}") catch return error.OutOfMemory;
        }
        fn framePng(_: *anyopaque, a: std.mem.Allocator, after_gen: ?u64) SessionError!FrameResult {
            if (after_gen != null and after_gen.? == 5) {
                return .{ .png = null, .refresh_count = 5, .width = 320, .height = 240, .format = "rgb565" };
            }
            const png_bytes = a.dupe(u8, "\x89PNG\r\n\x1a\n") catch return error.OutOfMemory;
            return .{ .png = png_bytes, .refresh_count = 5, .width = 320, .height = 240, .format = "rgb565" };
        }
        fn touch(_: *anyopaque, _: TouchRequest) SessionError!void {}
        fn control(ctx: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) SessionError![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const n = @min(cmd.len, self.last_cmd.len);
            @memcpy(self.last_cmd[0..n], cmd[0..n]);
            self.last_cmd_len = n;
            return std.fmt.bufPrint(out_buf, "{s}={s}", .{ cmd, arg }) catch return error.InternalError;
        }
        fn loadElf(_: *anyopaque, _: ElfSlot, _: []const u8, _: []const u8, _: bool) SessionError!void {}
        fn uploadSd(_: *anyopaque, _: []const u8, _: []const u8) SessionError!void {}
        fn panelDims(_: *anyopaque) PanelDims {
            return .{ .width = 320, .height = 240, .format = "rgb565" };
        }
        fn listSdJson(_: *anyopaque, a: std.mem.Allocator) SessionError![]u8 {
            return a.dupe(u8, "{\"files\":[]}") catch return error.OutOfMemory;
        }
        fn reboot(_: *anyopaque) SessionError!void {}
        fn setPaused(_: *anyopaque, _: bool) SessionError!void {}
        fn readAudio(_: *anyopaque, since: u64, out_pcm: []i16) SessionError!AudioChunk {
            if (since >= 2 or out_pcm.len < 4) return .{ .sample_count = 0, .sample_rate_hz = 48_000, .next_seq = 2 };
            out_pcm[0] = 100;
            out_pcm[1] = -100;
            out_pcm[2] = 200;
            out_pcm[3] = -200;
            return .{ .sample_count = 4, .sample_rate_hz = 48_000, .next_seq = 2 };
        }
        fn eventState(_: *anyopaque) EventState {
            return .{ .refresh_count = 5, .audio_seq = 2 };
        }
        const vtable: SessionVTable = .{
            .statusJson = statusJson,
            .framePng = framePng,
            .touch = touch,
            .control = control,
            .loadElf = loadElf,
            .uploadSd = uploadSd,
            .panelDims = panelDims,
            .listSdJson = listSdJson,
            .reboot = reboot,
            .setPaused = setPaused,
            .readAudio = readAudio,
            .eventState = eventState,
        };
    };

    var stub: Stub = .{};
    var srv = try Server.init(gpa, io, .{
        .bind = "127.0.0.1",
        .port = 0,
        .ui_html = "<html>ok</html>",
        .auth_token = "secret123",
        .sse_poll_ms = 10,
        .sse_keepalive_ms = 50,
    }, stub.handle());
    defer srv.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *Server) void {
            s.run() catch |err| std.log.warn("test server exit: {s}", .{@errorName(err)});
        }
    }.run, .{&srv});
    defer {
        srv.stop();
        srv_thread.join();
    }

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", srv.port());

    // 1. Unauthenticated -> 401
    {
        const resp = try httpRoundTrip(gpa, io, addr, "GET /api/status HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "401 Unauthorized") != null);
    }

    // 2. Index with Bearer auth -> 200 + CSP header
    {
        const resp = try httpRoundTrip(
            gpa,
            io,
            addr,
            "GET / HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret123\r\n\r\n",
        );
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "200 OK") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp, "Content-Security-Policy:") != null);
    }

    // 3. Frame PNG returns X-Frame-* headers & 304 on matching ?after=5
    {
        const resp = try httpRoundTrip(
            gpa,
            io,
            addr,
            "GET /api/frame?after=0 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret123\r\n\r\n",
        );
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "X-Frame-Gen: 5") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp, "X-Frame-Width: 320") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp, "X-Frame-Height: 240") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp, "X-Frame-Format: rgb565") != null);

        const resp304 = try httpRoundTrip(
            gpa,
            io,
            addr,
            "GET /api/frame?after=5 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret123\r\n\r\n",
        );
        defer gpa.free(resp304);
        try std.testing.expect(std.mem.indexOf(u8, resp304, "304 Not Modified") != null);
    }

    // 4. Audio returns PCM payload + X-Audio-Seq/Rate
    {
        const resp = try httpRoundTrip(
            gpa,
            io,
            addr,
            "GET /api/audio?since=0 HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret123\r\n\r\n",
        );
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "X-Audio-Seq: 2") != null);
        try std.testing.expect(std.mem.indexOf(u8, resp, "X-Audio-Rate: 48000") != null);
    }

    // 5. Dynamic touch bounds reject x=320 on 320x240 panel
    {
        const body = "{\"action\":\"tap\",\"x\":320,\"y\":10}";
        const req = try std.fmt.allocPrint(
            gpa,
            "POST /api/touch HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret123\r\n" ++
                "Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ body.len, body },
        );
        defer gpa.free(req);
        const resp = try httpRoundTrip(gpa, io, addr, req);
        defer gpa.free(resp);
        try std.testing.expect(std.mem.indexOf(u8, resp, "400 Bad Request") != null);
    }

    // 6. RA8EMU-1615: reject non-loopback bind without auth token, bad Host, CSRF, missing Content-Type, and ?token=
    try std.testing.expectError(
        error.AuthRequiredForNonLoopback,
        Server.init(gpa, io, .{ .bind = "0.0.0.0", .port = 0, .ui_html = "<html></html>" }, stub.handle()),
    );
    {
        const bad_host = try httpRoundTrip(
            gpa,
            io,
            addr,
            "GET /api/status HTTP/1.1\r\nHost: evil.example\r\nAuthorization: Bearer secret123\r\n\r\n",
        );
        defer gpa.free(bad_host);
        try std.testing.expect(std.mem.indexOf(u8, bad_host, "421 Misdirected Request") != null);

        const qtok = try httpRoundTrip(gpa, io, addr, "GET /?token=secret123 HTTP/1.1\r\nHost: localhost\r\n\r\n");
        defer gpa.free(qtok);
        try std.testing.expect(std.mem.indexOf(u8, qtok, "400 Bad Request") != null);
        try std.testing.expect(std.mem.indexOf(u8, qtok, "Set-Cookie:") == null);

        const csrf = try httpRoundTrip(
            gpa,
            io,
            addr,
            "POST /api/reboot HTTP/1.1\r\nHost: localhost\r\nOrigin: https://evil.example\r\n" ++
                "Authorization: Bearer secret123\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}",
        );
        defer gpa.free(csrf);
        try std.testing.expect(std.mem.indexOf(u8, csrf, "403 Forbidden") != null);

        const no_ct = try httpRoundTrip(
            gpa,
            io,
            addr,
            "POST /api/reboot HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer secret123\r\nContent-Length: 0\r\n\r\n",
        );
        defer gpa.free(no_ct);
        try std.testing.expect(std.mem.indexOf(u8, no_ct, "415 Unsupported Media Type") != null);

        const login_body = "{\"token\":\"secret123\"}";
        const login_req = try std.fmt.allocPrint(
            gpa,
            "POST /api/auth/login HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" ++
                "Content-Length: {d}\r\n\r\n{s}",
            .{ login_body.len, login_body },
        );
        defer gpa.free(login_req);
        const login_resp = try httpRoundTrip(gpa, io, addr, login_req);
        defer gpa.free(login_resp);
        try std.testing.expect(std.mem.indexOf(u8, login_resp, "200 OK") != null);
        try std.testing.expect(
            std.mem.indexOf(u8, login_resp, "Set-Cookie: ra8_web_token=secret123; HttpOnly; SameSite=Strict; Path=/") != null,
        );
    }
}

fn httpRoundTrip(gpa: std.mem.Allocator, io: std.Io, addr: std.Io.net.IpAddress, req: []const u8) ![]u8 {
    const s = try addr.connect(io, .{ .mode = .stream });
    defer s.close(io);
    var wbuf: [512]u8 = undefined;
    var sw = s.writer(io, &wbuf);
    try sw.interface.writeAll(req);
    try sw.interface.flush();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rbuf: [1024]u8 = undefined;
    var sr = s.reader(io, &rbuf);
    while (true) {
        const chunk = sr.interface.peekGreedy(1) catch break;
        try out.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
    }
    return out.toOwnedSlice(gpa);
}
