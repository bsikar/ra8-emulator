//! HTTP request handlers (`POST`/`GET` SSE/`DELETE /mcp`) for Mode 3 Streamable HTTP.
const http_auth = @import("http_auth.zig");
const http_security = @import("http_security.zig");
const http_session = @import("http_session.zig");
const mcp = @import("mcp");
const std = @import("std");

pub const keepalive_frame: []const u8 = ": keepalive\n\n";

pub const HandlerCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    pool: *http_session.SessionPool,
    stopping: *std.atomic.Value(bool),
    sse_keepalive_ms: u64,
    max_body_bytes: usize,
    rate_limit_per_min: u32,
};

const ParsedPost = struct {
    body: []u8,
    msg: mcp.jsonrpc.Message,
};

pub fn handlePost(
    h: HandlerCtx,
    request: *std.http.Server.Request,
    hdrs: http_security.ExtractedHeaders,
    arena: std.mem.Allocator,
    principal: http_auth.AuthenticatedPrincipal,
) !bool {
    if (!http_security.isJsonContentType(hdrs.content_type)) {
        return try http_security.sendSimple(
            request,
            .unsupported_media_type,
            "{\"error\":\"Content-Type must be application/json\"}",
        );
    }
    const post = try readAndParsePost(h, request, arena) orelse return false;
    const is_init = switch (post.msg) {
        .request => |r| std.mem.eql(u8, r.method, "initialize"),
        else => false,
    };
    const creates_session = is_init and hdrs.session_id == null;
    if (creates_session and !isValidInitRequest(arena, post.msg.request)) {
        return try sendInvalidInitParams(request, arena, post.msg.request.id);
    }
    const sess = try resolvePostSession(h, request, hdrs, principal, is_init) orelse return false;
    defer sess.release(h.gpa);
    return try finishPostDispatch(h, request, sess, principal.sub, post, creates_session);
}

fn readAndParsePost(
    h: HandlerCtx,
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
) !?ParsedPost {
    const body = readBodyLimited(request, arena, h.max_body_bytes) catch |err| {
        _ = switch (err) {
            error.PayloadTooLarge => try http_security.sendSimple(
                request,
                .payload_too_large,
                "{\"error\":\"request body too large\"}",
            ),
            error.HttpExpectationFailed => try http_security.sendSimple(
                request,
                .expectation_failed,
                "{\"error\":\"unsupported Expect header\"}",
            ),
            else => try http_security.sendSimple(request, .bad_request, "{\"error\":\"body read error\"}"),
        };
        return null;
    };
    const parsed_msg = mcp.jsonrpc.parseMessageBounded(arena, body, .{
        .max_depth = 16,
        .max_keys = 128,
        .max_array_items = 4096,
        .max_bytes = h.max_body_bytes,
    }) catch {
        _ = try http_security.sendSimple(request, .bad_request, "{\"error\":\"invalid JSON-RPC message\"}");
        return null;
    };
    return .{ .body = body, .msg = parsed_msg };
}

fn finishPostDispatch(
    h: HandlerCtx,
    request: *std.http.Server.Request,
    sess: *http_session.HttpSession,
    principal_sub: []const u8,
    post: ParsedPost,
    creates_session: bool,
) !bool {
    if (!sess.allowRequest(h.io, http_session.monotonicMs(h.io), h.rate_limit_per_min)) {
        if (creates_session) _ = h.pool.remove(&sess.id, principal_sub);
        return try sendRateLimited(request);
    }
    const keep_alive = dispatchPostMessage(h, request, sess, principal_sub, post.msg, post.body) catch |err| {
        if (creates_session) _ = h.pool.remove(&sess.id, principal_sub);
        return err;
    };
    if (creates_session and sess.lifecycle.load(.acquire) == @backingInt(mcp.server.LifecycleState.uninitialized)) {
        _ = h.pool.remove(&sess.id, principal_sub);
    }
    return keep_alive;
}

fn isValidInitRequest(arena: std.mem.Allocator, req: mcp.jsonrpc.Request) bool {
    _ = mcp.jsonrpc.decodeParams(mcp.protocol.InitializeParams, arena, req.params) catch return false;
    return true;
}

fn sendInvalidInitParams(
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
    id: mcp.jsonrpc.Id,
) !bool {
    const err_body = try mcp.jsonrpc.formatErrorResponseAlloc(
        arena,
        id,
        mcp.jsonrpc.ErrorCode.INVALID_PARAMS,
        "Invalid initialize params",
        null,
    );
    return try http_security.sendSimple(request, .ok, err_body);
}

fn sendRateLimited(request: *std.http.Server.Request) !bool {
    try request.respond("{\"error\":\"rate limit exceeded\"}", .{
        .status = .too_many_requests,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "retry-after", .value = "60" },
        },
    });
    return false;
}

fn resolvePostSession(
    h: HandlerCtx,
    request: *std.http.Server.Request,
    hdrs: http_security.ExtractedHeaders,
    principal: http_auth.AuthenticatedPrincipal,
    is_init: bool,
) !?*http_session.HttpSession {
    if (is_init and hdrs.session_id == null) {
        return h.pool.create(principal.sub, principal.caps) catch |err| switch (err) {
            error.SessionLimitReached => {
                _ = try http_security.sendSimple(
                    request,
                    .service_unavailable,
                    "{\"error\":\"max active MCP sessions reached\"}",
                );
                return null;
            },
            else => return err,
        };
    }
    const sid_hdr = hdrs.session_id orelse {
        _ = try http_security.sendSimple(request, .bad_request, "{\"error\":\"missing Mcp-Session-Id\"}");
        return null;
    };
    return switch (h.pool.findAndRetain(sid_hdr, principal.sub)) {
        .ok => |s| s,
        .not_found => blk: {
            _ = try http_security.sendSimple(request, .not_found, "{\"error\":\"unknown Mcp-Session-Id\"}");
            break :blk null;
        },
        .forbidden => blk: {
            _ = try http_security.sendSimple(request, .forbidden, "{\"error\":\"session principal mismatch\"}");
            break :blk null;
        },
    };
}

fn dispatchPostMessage(
    h: HandlerCtx,
    request: *std.http.Server.Request,
    sess: *http_session.HttpSession,
    principal_sub: []const u8,
    parsed_msg: mcp.jsonrpc.Message,
    body: []const u8,
) !bool {
    const sid_slice: []const u8 = &sess.id;
    sess.rpc_mutex.lockUncancelable(h.io);
    const maybe_resp = sess.bridge.server.handleMessage(body, .{
        .principal = principal_sub,
        .session_id = sid_slice,
        .lifecycle_override = &sess.lifecycle,
    }) catch |err| {
        sess.rpc_mutex.unlock(h.io);
        return err;
    };
    sess.rpc_mutex.unlock(h.io);
    sess.drainSubscriptions(h.gpa, h.io);

    if (parsed_msg != .request or maybe_resp == null) {
        if (maybe_resp) |r| h.gpa.free(r);
        try request.respond("", .{
            .status = .accepted,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "mcp-session-id", .value = sid_slice },
                .{ .name = "mcp-protocol-version", .value = mcp.protocol.PROTOCOL_VERSION },
            },
        });
        return false;
    }
    const resp = maybe_resp.?;
    defer h.gpa.free(resp);
    try request.respond(resp, .{
        .status = .ok,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "mcp-session-id", .value = sid_slice },
            .{ .name = "mcp-protocol-version", .value = mcp.protocol.PROTOCOL_VERSION },
        },
    });
    return false;
}

pub fn handleGetSse(
    h: HandlerCtx,
    request: *std.http.Server.Request,
    hdrs: http_security.ExtractedHeaders,
    principal_sub: []const u8,
) !bool {
    if (!http_security.acceptContains(hdrs.accept, "text/event-stream")) {
        return try http_security.sendSimple(
            request,
            .not_acceptable,
            "{\"error\":\"GET /mcp requires Accept: text/event-stream\"}",
        );
    }
    const sid_hdr = hdrs.session_id orelse {
        return try http_security.sendSimple(request, .bad_request, "{\"error\":\"missing Mcp-Session-Id\"}");
    };
    const sess = switch (h.pool.findAndRetain(sid_hdr, principal_sub)) {
        .ok => |s| s,
        .not_found => return try http_security.sendSimple(request, .not_found, "{\"error\":\"unknown session\"}"),
        .forbidden => return try http_security.sendSimple(request, .forbidden, "{\"error\":\"wrong principal\"}"),
    };
    defer sess.release(h.gpa);

    var last_seen: u64 = 0;
    if (hdrs.last_event_id) |lei| {
        last_seen = std.fmt.parseInt(u64, std.mem.trim(u8, lei, " \t"), 10) catch 0;
    }
    const sid_slice: []const u8 = &sess.id;
    var stream_buf: [4096]u8 = undefined;
    var bw = try request.respondStreaming(&stream_buf, .{
        .respond_options = .{
            .status = .ok,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
                .{ .name = "x-accel-buffering", .value = "no" },
                .{ .name = "mcp-session-id", .value = sid_slice },
                .{ .name = "mcp-protocol-version", .value = mcp.protocol.PROTOCOL_VERSION },
            },
        },
    });
    try bw.flush();
    runSseLoop(h, sess, &bw, &last_seen);
    bw.end() catch |err| std.log.debug("mcp-http: sse end: {s}", .{@errorName(err)});
    return false;
}

fn runSseLoop(
    h: HandlerCtx,
    sess: *http_session.HttpSession,
    bw: *std.http.BodyWriter,
    last_seen: *u64,
) void {
    const keepalive_ms: i64 = @intCast(@max(h.sse_keepalive_ms, 10));
    while (!h.stopping.load(.acquire) and !sess.closed.load(.acquire)) {
        if (!flushPendingEvents(h, sess, bw, last_seen)) return;
        if (!waitOrSendKeepalive(h, sess, bw, last_seen.*, keepalive_ms)) return;
    }
}

fn waitOrSendKeepalive(
    h: HandlerCtx,
    sess: *http_session.HttpSession,
    bw: *std.http.BodyWriter,
    last_seen: u64,
    keepalive_ms: i64,
) bool {
    sess.sse_mutex.lockUncancelable(h.io);
    const has_new = sess.hasNewEventLocked(last_seen);
    if (has_new or sess.closed.load(.acquire) or h.stopping.load(.acquire)) {
        sess.sse_mutex.unlock(h.io);
        return true;
    }
    const timed_out = waitForEventOrKeepalive(h.io, sess, keepalive_ms);
    sess.sse_mutex.unlock(h.io);
    if (!timed_out or h.stopping.load(.acquire) or sess.closed.load(.acquire)) return true;
    bw.writer.writeAll(keepalive_frame) catch return false;
    bw.writer.flush() catch return false;
    bw.flush() catch return false;
    return true;
}

fn flushPendingEvents(
    h: HandlerCtx,
    sess: *http_session.HttpSession,
    bw: *std.http.BodyWriter,
    last_seen: *u64,
) bool {
    var pending: std.ArrayList(http_session.SseEvent) = .empty;
    defer {
        for (pending.items) |ev| {
            h.gpa.free(ev.data);
        }
        pending.deinit(h.gpa);
    }
    collectPendingEvents(h, sess, &pending, last_seen);
    if (pending.items.len == 0) return true;
    for (pending.items) |ev| {
        bw.writer.print("id: {d}\nevent: message\ndata: {s}\n\n", .{ ev.id, ev.data }) catch return false;
    }
    bw.writer.flush() catch return false;
    bw.flush() catch return false;
    return true;
}

fn collectPendingEvents(
    h: HandlerCtx,
    sess: *http_session.HttpSession,
    pending: *std.ArrayList(http_session.SseEvent),
    last_seen: *u64,
) void {
    sess.sse_mutex.lockUncancelable(h.io);
    defer sess.sse_mutex.unlock(h.io);
    sess.collectEventsLocked(h.gpa, pending, last_seen);
}

pub fn handleDelete(
    h: HandlerCtx,
    request: *std.http.Server.Request,
    hdrs: http_security.ExtractedHeaders,
    principal_sub: []const u8,
) !bool {
    const sid_hdr = hdrs.session_id orelse {
        return try http_security.sendSimple(request, .bad_request, "{\"error\":\"missing Mcp-Session-Id\"}");
    };
    return switch (h.pool.remove(sid_hdr, principal_sub)) {
        .deleted => blk: {
            try request.respond("", .{ .status = .no_content, .keep_alive = false });
            break :blk false;
        },
        .not_found => try http_security.sendSimple(request, .not_found, "{\"error\":\"unknown session\"}"),
        .forbidden => try http_security.sendSimple(request, .forbidden, "{\"error\":\"wrong principal\"}"),
    };
}

fn waitForEventOrKeepalive(io: std.Io, sess: *http_session.HttpSession, keepalive_ms: i64) bool {
    sess.sse_cond.waitTimeout(io, &sess.sse_mutex, .{
        .duration = .{ .raw = .fromMilliseconds(keepalive_ms), .clock = .awake },
    }) catch |err| switch (err) {
        error.Timeout => return true,
        error.Canceled => return false,
    };
    return false;
}

fn readBodyLimited(
    request: *std.http.Server.Request,
    arena: std.mem.Allocator,
    max_bytes: usize,
) ![]u8 {
    if (request.head.content_length) |cl| {
        if (cl > max_bytes) {
            request.head.expect = null;
            return error.PayloadTooLarge;
        }
    }
    var rbuf: [4096]u8 = undefined;
    const reader = try request.readerExpectContinue(&rbuf);
    var out: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = reader.readSliceShort(&chunk) catch |err| return err;
        if (n == 0) break;
        if (out.items.len + n > max_bytes) return error.PayloadTooLarge;
        try out.appendSlice(arena, chunk[0..n]);
    }
    return try out.toOwnedSlice(arena);
}
