//! RFC 6455 WebSocket Handshake and HTTP Upgrade parser for RA8EMU-1241.
const std = @import("std");

/// RFC 6455 magic GUID for Sec-WebSocket-Accept computation (§1.3).
const rfc6455_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Maximum length of Sec-WebSocket-Key allowed (standard Base64 key is 24 bytes).
const max_key_len: usize = 64;

/// Length of computed Sec-WebSocket-Accept string (28 bytes).
pub const accept_len: usize = std.base64.standard.Encoder.calcSize(std.crypto.hash.Sha1.digest_length);

/// Buffer size to format a 101 Switching Protocols response.
pub const response_buf_size: usize = 256;

/// Handshake errors during detection and header parsing.
pub const Error = error{
    IncompleteRequest,
    IncompleteHeaders,
    InvalidMethod,
    NotGetMethod,
    MissingKey,
    InvalidKey,
    InvalidUpgrade,
    NotWebSocket,
    InvalidConnection,
    UnsupportedVersion,
    ForbiddenOrigin,
    BufferTooSmall,
};

pub const unauthorized_response =
    "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";

/// Result of parsing an HTTP upgrade request.
pub const Request = struct {
    path: []const u8,
    key: []const u8,
    origin: ?[]const u8,
    bearer_token: ?[]const u8 = null,
    wants_observer: bool = false,
    is_websocket: bool,
    connection_upgrade: bool,
    version_13: bool,
};

/// Constant-time bearer check against an optional daemon token.
pub fn verifyBearer(req: Request, expected_opt: ?[]const u8) bool {
    const expected = expected_opt orelse return true;
    const got = req.bearer_token orelse return false;
    if (expected.len == 0 or expected.len > 256 or got.len > 256) return false;
    var exp_buf: [256]u8 = @splat(0);
    var got_buf: [256]u8 = @splat(0);
    @memcpy(exp_buf[0..expected.len], expected);
    @memcpy(got_buf[0..got.len], got);
    return std.crypto.timing_safe.eql([256]u8, exp_buf, got_buf) and expected.len == got.len;
}

/// Checks if incoming bytes begin with an HTTP GET request (auto-detection).
fn isHttpUpgrade(bytes: []const u8) bool {
    if (bytes.len < 4) return false;
    return std.mem.startsWith(u8, bytes, "GET ");
}

/// Checks if an Origin header is permitted.
/// Missing Origin (non-browser) is allowed; `Origin: null` (sandboxed iframe) is rejected.
fn isOriginAllowed(origin: ?[]const u8) bool {
    const org = origin orelse return true;
    if (org.len == 0 or std.mem.eql(u8, org, "null")) return false;
    const allowed_prefixes = [_][]const u8{
        "http://localhost", "https://localhost",
        "http://127.0.0.1", "https://127.0.0.1",
        "http://[::1]",     "https://[::1]",
    };
    for (allowed_prefixes) |prefix| {
        if (std.mem.startsWith(u8, org, prefix)) {
            return isValidOriginSuffix(org[prefix.len..]);
        }
    }
    return false;
}

fn isValidOriginSuffix(suffix: []const u8) bool {
    if (suffix.len == 0) return true;
    if (suffix[0] != ':') return false;
    const port_str = suffix[1..];
    if (port_str.len == 0 or port_str.len > 5) return false;
    return (std.fmt.parseInt(u16, port_str, 10) catch return false) > 0;
}

/// Checks if a comma/space-separated header value contains `token` (case-insensitive).
fn containsTokenIgnoreCase(header_val: []const u8, token: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, header_val, ", \t\r\n");
    while (it.next()) |part| {
        if (std.ascii.eqlIgnoreCase(part, token)) return true;
    }
    return false;
}

/// Finds the end of HTTP headers (`\r\n\r\n` or `\n\n`) and returns the byte offset.
pub fn findHeaderEnd(bytes: []const u8) ?usize {
    if (std.mem.indexOf(u8, bytes, "\r\n\r\n")) |pos| return pos + 4;
    if (std.mem.indexOf(u8, bytes, "\n\n")) |pos| return pos + 2;
    return null;
}

/// Parses an HTTP WebSocket upgrade request from `bytes`.
pub fn parseRequest(bytes: []const u8) Error!Request {
    const header_end = findHeaderEnd(bytes) orelse return error.IncompleteRequest;
    const header_text = bytes[0..header_end];

    var lines = std.mem.splitScalar(u8, header_text, '\n');
    const req_line = lines.next() orelse return error.IncompleteRequest;
    const trimmed_req = std.mem.trim(u8, req_line, " \r\t");

    var parts = std.mem.tokenizeScalar(u8, trimmed_req, ' ');
    const method = parts.next() orelse return error.InvalidMethod;
    if (!std.mem.eql(u8, method, "GET")) return error.InvalidMethod;

    const raw_path = parts.next() orelse "/";
    const query_state = parseQueryState(raw_path);

    var state: ParseState = .{
        .bearer_token = query_state.token,
        .wants_observer = query_state.wants_observer,
    };
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) break;
        parseHeaderLine(&state, trimmed);
    }

    if (!state.is_ws) return error.InvalidUpgrade;
    if (!state.conn_upgrade) return error.InvalidConnection;
    const found_key = state.key orelse return error.MissingKey;
    if (found_key.len == 0 or found_key.len > max_key_len) return error.InvalidKey;
    if (state.has_version and !state.ver_13) return error.UnsupportedVersion;
    if (!isOriginAllowed(state.origin)) return error.ForbiddenOrigin;

    return Request{
        .path = query_state.clean_path,
        .key = found_key,
        .origin = state.origin,
        .bearer_token = state.bearer_token,
        .wants_observer = state.wants_observer,
        .is_websocket = state.is_ws,
        .connection_upgrade = state.conn_upgrade,
        .version_13 = if (state.has_version) state.ver_13 else true,
    };
}

const ParseState = struct {
    key: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    bearer_token: ?[]const u8 = null,
    wants_observer: bool = false,
    is_ws: bool = false,
    conn_upgrade: bool = false,
    ver_13: bool = false,
    has_version: bool = false,
};

const QueryState = struct {
    clean_path: []const u8,
    token: ?[]const u8 = null,
    wants_observer: bool = false,
};

fn parseQueryState(raw_path: []const u8) QueryState {
    const qmark = std.mem.indexOfScalar(u8, raw_path, '?') orelse return .{ .clean_path = raw_path };
    var out: QueryState = .{ .clean_path = raw_path[0..qmark] };
    var pairs = std.mem.tokenizeScalar(u8, raw_path[qmark + 1 ..], '&');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const k = pair[0..eq];
        const v = pair[eq + 1 ..];
        if (std.mem.eql(u8, k, "token") and v.len > 0) out.token = v;
        if (std.mem.eql(u8, k, "role") and std.mem.eql(u8, v, "observer")) out.wants_observer = true;
    }
    return out;
}

fn parseHeaderLine(state: *ParseState, trimmed: []const u8) void {
    const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return;
    const name = trimmed[0..colon];
    const val = std.mem.trim(u8, trimmed[colon + 1 ..], " \r\t");
    if (std.ascii.eqlIgnoreCase(name, "upgrade")) {
        if (containsTokenIgnoreCase(val, "websocket")) state.is_ws = true;
    } else if (std.ascii.eqlIgnoreCase(name, "connection")) {
        if (containsTokenIgnoreCase(val, "upgrade")) state.conn_upgrade = true;
    } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-key")) {
        state.key = val;
    } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-version")) {
        state.has_version = true;
        if (std.mem.eql(u8, val, "13")) state.ver_13 = true;
    } else {
        parseAuthOrOriginHeader(state, name, val);
    }
}

fn parseAuthOrOriginHeader(state: *ParseState, name: []const u8, val: []const u8) void {
    if (std.ascii.eqlIgnoreCase(name, "origin")) {
        state.origin = val;
    } else if (std.ascii.eqlIgnoreCase(name, "authorization") and val.len > 7) {
        if (std.ascii.eqlIgnoreCase(val[0..7], "Bearer ")) {
            const tok = std.mem.trim(u8, val[7..], " \t");
            if (tok.len > 0) state.bearer_token = tok;
        }
    }
}

pub const parse = parseRequest;

/// Computes the Sec-WebSocket-Accept response header value from client `key`.
pub fn computeAccept(key: []const u8, out: *[accept_len]u8) void {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(key);
    hasher.update(rfc6455_guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    hasher.final(&digest);
    _ = std.base64.standard.Encoder.encode(out, &digest);
}

/// Formats the HTTP 101 Switching Protocols response into `out`.
pub fn formatResponse(accept_key: *const [accept_len]u8, out: []u8) Error![]const u8 {
    const template_pre =
        "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: ";
    const template_post = "\r\n\r\n";
    const total_len = template_pre.len + accept_len + template_post.len;

    if (out.len < total_len) return error.BufferTooSmall;

    @memcpy(out[0..template_pre.len], template_pre);
    @memcpy(out[template_pre.len..][0..accept_len], accept_key);
    @memcpy(out[template_pre.len + accept_len ..][0..template_post.len], template_post);

    return out[0..total_len];
}

const ws_handshake = @This();

test "ws_handshake auto-detection detects HTTP GET vs raw TCP RPC" {
    try std.testing.expect(ws_handshake.isHttpUpgrade("GET / HTTP/1.1\r\n"));
    try std.testing.expect(ws_handshake.isHttpUpgrade("GET /ws HTTP/1.1\r\n"));
    // Raw TCP RPC hello starts with 0x0A 0x00 0x00 0x00 0x01 0x00 'R' 'A' '8' 'R'
    const raw_hello = [_]u8{ 0x0A, 0x00, 0x00, 0x00, 0x01, 0x00, 0x52, 0x38, 0x41, 0x52 };
    try std.testing.expect(!ws_handshake.isHttpUpgrade(&raw_hello));
    try std.testing.expect(!ws_handshake.isHttpUpgrade("POST / HTTP/1.1\r\n"));
    try std.testing.expect(!ws_handshake.isHttpUpgrade(""));
}

test "ws_handshake parses valid RFC 6455 upgrade request" {
    const req_text =
        "GET /ws HTTP/1.1\r\n" ++
        "Host: localhost:8080\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Origin: http://localhost:4200\r\n" ++
        "Sec-WebSocket-Version: 13\r\n" ++
        "\r\n";

    const req = try ws_handshake.parseRequest(req_text);
    try std.testing.expectEqualStrings("/ws", req.path);
    try std.testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", req.key);
    try std.testing.expectEqualStrings("http://localhost:4200", req.origin.?);
    try std.testing.expect(req.is_websocket);
    try std.testing.expect(req.connection_upgrade);
    try std.testing.expect(req.version_13);
}

test "ws_handshake computes canonical RFC 6455 Sec-WebSocket-Accept" {
    var accept: [ws_handshake.accept_len]u8 = undefined;
    ws_handshake.computeAccept("dGhlIHNhbXBsZSBub25jZQ==", &accept);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
}

test "ws_handshake formats HTTP 101 Switching Protocols response" {
    var accept: [ws_handshake.accept_len]u8 = undefined;
    ws_handshake.computeAccept("dGhlIHNhbXBsZSBub25jZQ==", &accept);

    var resp_buf: [ws_handshake.response_buf_size]u8 = undefined;
    const resp = try ws_handshake.formatResponse(&accept, &resp_buf);

    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "Upgrade: websocket\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Connection: Upgrade\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\n"));
}

test "ws_handshake validates permitted and rejected origins" {
    try std.testing.expect(isOriginAllowed(null));
    try std.testing.expect(isOriginAllowed("http://localhost:4200"));
    try std.testing.expect(isOriginAllowed("http://localhost"));
    try std.testing.expect(isOriginAllowed("http://127.0.0.1:4200"));
    try std.testing.expect(isOriginAllowed("http://127.0.0.1"));
    try std.testing.expect(isOriginAllowed("https://localhost:8443"));
    try std.testing.expect(!isOriginAllowed("http://evil.com"));
    try std.testing.expect(!isOriginAllowed("http://localhost.evil.com"));
    try std.testing.expect(isOriginAllowed("http://[::1]:4200"));
    try std.testing.expect(!isOriginAllowed("null"));
    try std.testing.expect(!isOriginAllowed(""));
    try std.testing.expect(!isOriginAllowed("http://localhost:80@evil.com"));
    try std.testing.expect(!isOriginAllowed("http://localhost/path"));
    try std.testing.expect(!isOriginAllowed("http://localhost:0"));
    try std.testing.expect(!isOriginAllowed("https://evil.org:4200"));
}

test "ws_handshake handles case-insensitive headers and multi-token connection" {
    const req_text =
        "GET / HTTP/1.1\r\n" ++
        "host: localhost:8080\r\n" ++
        "upgrade: WebSocket\r\n" ++
        "connection: keep-alive, Upgrade\r\n" ++
        "sec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "\r\n";

    const req = try ws_handshake.parseRequest(req_text);
    try std.testing.expect(req.is_websocket);
    try std.testing.expect(req.connection_upgrade);
}

test "ws_handshake error rejection for malformed and invalid requests" {
    // Incomplete request
    try std.testing.expectError(
        error.IncompleteRequest,
        ws_handshake.parseRequest("GET / HTTP/1.1\r\nUpgrade: websocket\r\n"),
    );

    // Not GET method
    try std.testing.expectError(error.InvalidMethod, ws_handshake.parseRequest("POST / HTTP/1.1\r\n\r\n"));

    // Missing key
    const no_key =
        "GET / HTTP/1.1\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n\r\n";
    try std.testing.expectError(error.MissingKey, ws_handshake.parseRequest(no_key));

    // Unsupported version
    const bad_ver =
        "GET / HTTP/1.1\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Version: 8\r\n\r\n";
    try std.testing.expectError(error.UnsupportedVersion, ws_handshake.parseRequest(bad_ver));

    // Forbidden origin
    const bad_origin =
        "GET / HTTP/1.1\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Origin: http://evil.attacker.com\r\n\r\n";
    try std.testing.expectError(error.ForbiddenOrigin, ws_handshake.parseRequest(bad_origin));
}

test "ws_handshake parses bearer header, query token, and observer role" {
    const raw_hdr =
        "GET /rpc HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:4567\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Authorization: Bearer secret-xyz\r\n\r\n";
    const req_hdr = try ws_handshake.parseRequest(raw_hdr);
    try std.testing.expectEqualStrings("/rpc", req_hdr.path);
    try std.testing.expectEqualStrings("secret-xyz", req_hdr.bearer_token.?);
    try std.testing.expect(!req_hdr.wants_observer);
    try std.testing.expect(ws_handshake.verifyBearer(req_hdr, "secret-xyz"));
    try std.testing.expect(!ws_handshake.verifyBearer(req_hdr, "wrong"));
    try std.testing.expect(ws_handshake.verifyBearer(req_hdr, null));

    const raw_q =
        "GET /rpc?token=qtok-99&role=observer HTTP/1.1\r\n" ++
        "Host: localhost:4567\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    const req_q = try ws_handshake.parseRequest(raw_q);
    try std.testing.expectEqualStrings("/rpc", req_q.path);
    try std.testing.expectEqualStrings("qtok-99", req_q.bearer_token.?);
    try std.testing.expect(req_q.wants_observer);
    try std.testing.expect(ws_handshake.verifyBearer(req_q, "qtok-99"));
    try std.testing.expect(!ws_handshake.verifyBearer(.{
        .path = "/",
        .key = "k",
        .origin = null,
        .is_websocket = true,
        .connection_upgrade = true,
        .version_13 = true,
    }, "required"));
    try std.testing.expect(!ws_handshake.verifyBearer(req_hdr, ""));
}
