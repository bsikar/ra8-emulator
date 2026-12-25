//! MCP 2025-06-18 Streamable HTTP / SSE transport framing (RA8EMU-1509).
//!
//! Implements strict HTTP/1.1 framing for `POST`/`GET`/`DELETE /mcp`,
//! `Mcp-Session-Id` lifecycle tracking, a bounded `Last-Event-ID` replay ring,
//! strict `Origin` validation, and 20-25s SSE `: keepalive\n\n` pings with
//! `Cache-Control: no-cache` and `X-Accel-Buffering: no` for Cloudflare
//! orange-cloud proxy compatibility (100s idle read timeout).
const std = @import("std");

const sse_stream = @import("sse_stream.zig");

pub const default_endpoint: []const u8 = "/mcp";
pub const well_known_path: []const u8 = "/.well-known/oauth-protected-resource";
pub const keepalive_frame = sse_stream.keepalive_frame;
pub const default_keepalive_ms = sse_stream.default_keepalive_ms;
pub const min_keepalive_ms = sse_stream.min_keepalive_ms;
pub const max_keepalive_ms = sse_stream.max_keepalive_ms;

pub const max_header_bytes: usize = 16_384;
pub const max_body_bytes: usize = 1_048_576;
pub const max_replay_events = sse_stream.max_replay_events;
pub const max_event_type_len = sse_stream.max_event_type_len;
pub const max_event_payload = sse_stream.max_event_payload;
pub const max_sessions = sse_stream.max_sessions;
pub const session_id_hex_len = sse_stream.session_id_hex_len;

pub const EventRing = sse_stream.EventRing;
pub const SessionStore = sse_stream.SessionStore;
pub const SseStream = sse_stream.SseStream;
pub const writeSseHeaders = sse_stream.writeSseHeaders;
pub const writeSseEvent = sse_stream.writeSseEvent;
pub const writeJsonResponse = sse_stream.writeJsonResponse;
pub const writeErrorResponse = sse_stream.writeErrorResponse;

pub const Error = error{
    Incomplete,
    BadRequest,
    MethodNotAllowed,
    NotFound,
    ForbiddenOrigin,
    PayloadTooLarge,
    UnsupportedMediaType,
    NotAcceptable,
    SmuggledTransferEncoding,
} || sse_stream.StreamError;

pub const Method = enum {
    post,
    get,
    delete,
};

pub const Config = struct {
    endpoint_path: []const u8 = default_endpoint,
    allowed_origins: []const []const u8 = &.{},
    allow_missing_origin: bool = true,
    keepalive_ms: u64 = default_keepalive_ms,
    /// Opt-in fast keepalive override for loopback E2E tests; production clamps to [20s, 25s].
    allow_fast_keepalive: bool = false,
    max_body_bytes: usize = 262_144,

    pub fn effectiveKeepaliveMs(self: Config) u64 {
        if (self.allow_fast_keepalive and self.keepalive_ms > 0) return self.keepalive_ms;
        return std.math.clamp(self.keepalive_ms, min_keepalive_ms, max_keepalive_ms);
    }

    pub fn initStream(self: Config, now_ms: u64) SseStream {
        return SseStream.initMs(self.effectiveKeepaliveMs(), now_ms);
    }
};

pub const Request = struct {
    method: Method,
    path: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    accept: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    last_event_id: ?u64 = null,
    protocol_version: ?[]const u8 = null,
    body: []const u8 = "",
    total_consumed: usize = 0,
};

pub const RouteAction = union(enum) {
    post_mcp: Request,
    get_sse: Request,
    delete_session: Request,
    well_known_resource: Request,
};

/// Parse one HTTP/1.1 request for the Streamable HTTP MCP transport.
pub fn parseRequest(raw: []const u8, config: Config) Error!Request {
    const hdr_end = std.mem.indexOf(u8, raw, "\r\n\r\n") orelse {
        if (raw.len > max_header_bytes) return Error.BadRequest;
        return Error.Incomplete;
    };
    if (hdr_end > max_header_bytes) return Error.BadRequest;

    const head = raw[0..hdr_end];
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    const req_line = lines.next() orelse return Error.BadRequest;
    var req = try parseRequestLine(req_line);

    var content_len: ?usize = null;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try applyHeaderLine(&req, line, &content_len);
    }

    const body_len = content_len orelse 0;
    const limit = @min(config.max_body_bytes, max_body_bytes);
    if (body_len > limit) return Error.PayloadTooLarge;
    const body_start = hdr_end + 4;
    if (raw.len - body_start < body_len) return Error.Incomplete;

    req.body = raw[body_start .. body_start + body_len];
    req.total_consumed = body_start + body_len;
    return req;
}

/// Strictly validate the HTTP `Origin` header against `config.allowed_origins`.
pub fn validateOrigin(config: Config, origin: ?[]const u8) Error!void {
    const value = origin orelse {
        if (!config.allow_missing_origin) return Error.ForbiddenOrigin;
        return;
    };
    if (value.len == 0 or std.mem.eql(u8, value, "null")) return Error.ForbiddenOrigin;
    for (value) |c| {
        if (c <= 0x20 or c == 0x7F) return Error.ForbiddenOrigin;
    }
    for (config.allowed_origins) |allowed| {
        if (std.mem.eql(u8, value, allowed)) return;
    }
    return Error.ForbiddenOrigin;
}

/// Validate `Origin`, path, and method-specific headers for Streamable HTTP.
pub fn routeRequest(req: Request, config: Config) Error!RouteAction {
    if (std.mem.eql(u8, req.path, well_known_path)) {
        if (req.method != .get) return Error.MethodNotAllowed;
        return .{ .well_known_resource = req };
    }
    if (!std.mem.eql(u8, req.path, config.endpoint_path)) return Error.NotFound;
    try validateOrigin(config, req.origin);
    return switch (req.method) {
        .post => blk: {
            if (!hasMediaToken(req.content_type, "application/json")) return Error.UnsupportedMediaType;
            break :blk .{ .post_mcp = req };
        },
        .get => blk: {
            if (!hasMediaToken(req.accept, "text/event-stream")) return Error.NotAcceptable;
            break :blk .{ .get_sse = req };
        },
        .delete => .{ .delete_session = req },
    };
}

fn parseRequestLine(line: []const u8) Error!Request {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const method_str = parts.next() orelse return Error.BadRequest;
    const raw_target = parts.next() orelse return Error.BadRequest;
    const version = parts.next() orelse return Error.BadRequest;
    if (parts.next() != null) return Error.BadRequest;
    if (!std.mem.eql(u8, version, "HTTP/1.1")) return Error.BadRequest;

    const method: Method = if (std.mem.eql(u8, method_str, "POST"))
        .post
    else if (std.mem.eql(u8, method_str, "GET"))
        .get
    else if (std.mem.eql(u8, method_str, "DELETE"))
        .delete
    else
        return Error.MethodNotAllowed;

    const q = std.mem.indexOfScalar(u8, raw_target, '?') orelse raw_target.len;
    return .{ .method = method, .path = raw_target[0..q] };
}

fn applyHeaderLine(req: *Request, line: []const u8, content_len: *?usize) Error!void {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return Error.BadRequest;
    const name = std.mem.trim(u8, line[0..colon], " \t");
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    if (name.len == 0) return Error.BadRequest;

    if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) return Error.SmuggledTransferEncoding;
    if (std.ascii.eqlIgnoreCase(name, "content-length")) {
        if (content_len.* != null) return Error.BadRequest;
        content_len.* = std.fmt.parseInt(usize, value, 10) catch return Error.BadRequest;
        return;
    }
    assignHeaderField(req, name, value) catch return Error.BadRequest;
}

fn assignHeaderField(req: *Request, name: []const u8, value: []const u8) !void {
    if (std.ascii.eqlIgnoreCase(name, "host")) {
        req.host = value;
    } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
        req.origin = value;
    } else if (std.ascii.eqlIgnoreCase(name, "accept")) {
        req.accept = value;
    } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
        req.content_type = value;
    } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
        req.authorization = value;
    } else if (std.ascii.eqlIgnoreCase(name, "mcp-session-id")) {
        req.session_id = value;
    } else if (std.ascii.eqlIgnoreCase(name, "mcp-protocol-version")) {
        req.protocol_version = value;
    } else if (std.ascii.eqlIgnoreCase(name, "last-event-id")) {
        req.last_event_id = try std.fmt.parseInt(u64, value, 10);
    }
}

fn hasMediaToken(header: ?[]const u8, wanted: []const u8) bool {
    const raw = header orelse return false;
    var items = std.mem.splitScalar(u8, raw, ',');
    while (items.next()) |item| {
        const semi = std.mem.indexOfScalar(u8, item, ';') orelse item.len;
        const token = std.mem.trim(u8, item[0..semi], " \t");
        if (std.ascii.eqlIgnoreCase(token, wanted)) return true;
    }
    return false;
}

test "parseRequest and routeRequest handle POST, GET SSE, DELETE, well-known, and strict Origin" {
    const cfg: Config = .{
        .allowed_origins = &.{"https://mcp.example.com"},
        .allow_missing_origin = false,
    };
    const post_raw =
        "POST /mcp HTTP/1.1\r\n" ++
        "Host: mcp.example.com\r\n" ++
        "Origin: https://mcp.example.com\r\n" ++
        "Content-Type: application/json; charset=utf-8\r\n" ++
        "Mcp-Session-Id: sess-123\r\n" ++
        "Content-Length: 15\r\n\r\n" ++
        "{\"jsonrpc\":\"2\"}";
    const parsed = try parseRequest(post_raw, cfg);
    try std.testing.expectEqual(Method.post, parsed.method);
    try std.testing.expectEqualStrings("sess-123", parsed.session_id.?);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2\"}", parsed.body);
    try std.testing.expect((try routeRequest(parsed, cfg)) == .post_mcp);

    var bad_origin = parsed;
    bad_origin.origin = "https://mcp.example.com.evil.example";
    try std.testing.expectError(Error.ForbiddenOrigin, routeRequest(bad_origin, cfg));

    bad_origin.origin = null;
    try std.testing.expectError(Error.ForbiddenOrigin, routeRequest(bad_origin, cfg));

    const smuggled =
        "POST /mcp HTTP/1.1\r\n" ++
        "Transfer-Encoding: chunked\r\n" ++
        "Content-Length: 0\r\n\r\n";
    try std.testing.expectError(Error.SmuggledTransferEncoding, parseRequest(smuggled, cfg));

    const get_raw =
        "GET /mcp HTTP/1.1\r\n" ++
        "Origin: https://mcp.example.com\r\n" ++
        "Accept: text/event-stream\r\n" ++
        "Last-Event-ID: 42\r\n\r\n";
    const get_req = try parseRequest(get_raw, cfg);
    try std.testing.expectEqual(@as(u64, 42), get_req.last_event_id.?);
    try std.testing.expect((try routeRequest(get_req, cfg)) == .get_sse);

    const wk_raw = "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: mcp.example.com\r\n\r\n";
    try std.testing.expect((try routeRequest(try parseRequest(wk_raw, cfg), cfg)) == .well_known_resource);
}

test "EventRing replays bounded Last-Event-ID window and detects overflow gaps" {
    var ring: EventRing = .{};
    for (0..max_replay_events + 5) |i| {
        var msg_buf: [32]u8 = undefined;
        const msg = try std.fmt.bufPrint(&msg_buf, "msg-{d}", .{i});
        _ = try ring.push("message", msg);
    }
    try std.testing.expectEqual(@as(u64, 5), ring.dropped);
    try std.testing.expectEqual(@as(u64, 6), ring.oldest_id);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    const gap_res = try ring.replayAfter(2, &out.writer);
    try std.testing.expect(gap_res.gap_detected);
    try std.testing.expectEqual(max_replay_events, gap_res.replayed);

    out.clearRetainingCapacity();
    const tail_res = try ring.replayAfter(ring.next_id - 3, &out.writer);
    try std.testing.expect(!tail_res.gap_detected);
    try std.testing.expectEqual(@as(usize, 2), tail_res.replayed);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "id: 132\nevent: message\ndata: msg-131\n\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "id: 133\nevent: message\ndata: msg-132\n\n") != null);
}

test "SseStream enforces 20-25s keepalive pings, fast test override, and Cloudflare headers" {
    const prod_cfg: Config = .{ .keepalive_ms = 90_000 };
    try std.testing.expectEqual(max_keepalive_ms, prod_cfg.effectiveKeepaliveMs());

    const fast_cfg: Config = .{ .keepalive_ms = 50, .allow_fast_keepalive = true };
    try std.testing.expectEqual(@as(u64, 50), fast_cfg.effectiveKeepaliveMs());

    var stream = prod_cfg.initStream(1_000);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeSseHeaders(&out.writer, "abcd1234");
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Content-Type: text/event-stream\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Cache-Control: no-cache\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "X-Accel-Buffering: no\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Mcp-Session-Id: abcd1234\r\n") != null);

    out.clearRetainingCapacity();
    try std.testing.expect(!try stream.writeKeepaliveIfDue(25_999, &out.writer));
    try std.testing.expect(try stream.writeKeepaliveIfDue(26_000, &out.writer));
    try std.testing.expectEqualStrings(": keepalive\n\n", out.written());
    try std.testing.expectEqual(@as(u64, 1), stream.keepalives_sent);
}

test "SessionStore creates, touches, and terminates Mcp-Session-Id entries" {
    var store: SessionStore = .{};
    const entropy = [_]u8{ 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0x10, 0x32, 0x54, 0x76, 0x98, 0xBA, 0xDC, 0xFE };
    const sid = try store.create(entropy, 100);
    try std.testing.expectEqual(@as(usize, 1), store.activeCount());
    try std.testing.expect(store.touch(sid, 200));
    try std.testing.expect(store.terminate(sid));
    try std.testing.expect(!store.touch(sid, 300));
    try std.testing.expectEqual(@as(usize, 0), store.activeCount());
}
