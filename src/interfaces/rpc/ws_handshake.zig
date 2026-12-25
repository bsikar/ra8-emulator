//! RFC 6455 WebSocket Handshake, HTTP Upgrade, and WS ticket request parser
//! (RA8EMU-1241, hardened in RA8EMU-1503).
const std = @import("std");

const ws_policy = @import("ws_policy.zig");

const rfc6455_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const max_key_len: usize = 64;

pub const accept_len: usize = std.base64.standard.Encoder.calcSize(std.crypto.hash.Sha1.digest_length);
pub const response_buf_size: usize = 384;
pub const ticket_response_buf_size: usize = 256;

pub const Error = ws_policy.Error;
pub const Policy = ws_policy.Policy;
pub const bad_request_response = ws_policy.bad_request_response;
pub const unauthorized_response = ws_policy.unauthorized_response;
pub const forbidden_response = ws_policy.forbidden_response;
pub const misdirected_response = ws_policy.misdirected_response;
pub const too_many_requests_response = ws_policy.too_many_requests_response;
pub const service_unavailable_response = ws_policy.service_unavailable_response;
pub const errorResponse = ws_policy.errorResponse;
pub const isHostAllowed = ws_policy.isHostAllowed;

/// Result of parsing an HTTP WebSocket upgrade request.
pub const Request = struct {
    path: []const u8,
    key: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8,
    bearer_token: ?[]const u8 = null,
    ws_ticket: ?[]const u8 = null,
    selected_protocol: ?[]const u8 = null,
    /// Voluntary attenuation hint only (`?role=observer`); never escalates privileges.
    wants_observer: bool = false,
    is_websocket: bool,
    connection_upgrade: bool,
    version_13: bool,
};

/// Result of parsing `POST /auth/ws-ticket`.
pub const TicketRequest = struct {
    bearer_token: ?[]const u8 = null,
    wants_observer: bool = false,
};

/// Constant-time bearer check against an optional daemon token.
pub fn verifyBearer(req: Request, expected_opt: ?[]const u8) bool {
    return verifyToken(req.bearer_token, expected_opt);
}

/// Constant-time token check against an optional expected secret.
pub fn verifyToken(got_opt: ?[]const u8, expected_opt: ?[]const u8) bool {
    const expected = expected_opt orelse return true;
    const got = got_opt orelse return false;
    if (expected.len == 0 or expected.len > 256 or got.len > 256) return false;
    var exp_buf: [256]u8 = @splat(0);
    var got_buf: [256]u8 = @splat(0);
    @memcpy(exp_buf[0..expected.len], expected);
    @memcpy(got_buf[0..got.len], got);
    return std.crypto.timing_safe.eql([256]u8, exp_buf, got_buf) and expected.len == got.len;
}

fn isHttpUpgrade(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.startsWith(u8, bytes, "GET ");
}

/// True when bytes begin with a `POST /auth/ws-ticket ` HTTP request line.
/// True when bytes request RFC 9728 `GET /.well-known/oauth-protected-resource`.
pub fn isOAuthMetadata(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "GET /.well-known/oauth-protected-resource ");
}

pub fn isTicketExchange(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "POST /auth/ws-ticket ") or
        std.mem.startsWith(u8, bytes, "POST /auth/ws-ticket?");
}

fn isOriginAllowed(origin: ?[]const u8) bool {
    return ws_policy.classifyOrigin(origin, &.{}) != .forbidden;
}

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

/// Parses an HTTP WebSocket upgrade request using the default security policy.
pub fn parseRequest(bytes: []const u8) Error!Request {
    return parseRequestWithPolicy(bytes, .{});
}

/// Parses an HTTP WebSocket upgrade request enforcing `policy`.
pub fn parseRequestWithPolicy(bytes: []const u8, policy: Policy) Error!Request {
    const header_end = findHeaderEnd(bytes) orelse return error.IncompleteRequest;
    var lines = std.mem.splitScalar(u8, bytes[0..header_end], '\n');
    const req_line = std.mem.trim(u8, lines.next() orelse return error.IncompleteRequest, " \r\t");
    var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
    const method = parts.next() orelse return error.InvalidMethod;
    if (!std.mem.eql(u8, method, "GET")) return error.InvalidMethod;

    const query_state = parseQueryState(parts.next() orelse "/");
    if (query_state.has_query_token and !policy.allow_legacy_query_token) {
        return error.QueryTokenDisabled;
    }
    var state: ParseState = .{
        .bearer_token = if (policy.allow_legacy_query_token) query_state.token else null,
        .ws_ticket = query_state.ticket,
        .wants_observer = query_state.wants_observer,
    };
    parseAllHeaders(&state, &lines);
    try validateUpgradeState(state, policy);
    return .{
        .path = query_state.clean_path,
        .key = state.key.?,
        .host = state.host,
        .origin = state.origin,
        .bearer_token = state.bearer_token,
        .ws_ticket = state.ws_ticket,
        .selected_protocol = state.selected_protocol,
        .wants_observer = state.wants_observer,
        .is_websocket = state.is_ws,
        .connection_upgrade = state.conn_upgrade,
        .version_13 = if (state.has_version) state.ver_13 else true,
    };
}

/// Parses `POST /auth/ws-ticket` enforcing Host, Origin, Sec-Fetch-Site, and no `?token=`.
pub fn parseTicketRequest(bytes: []const u8, policy: Policy) Error!TicketRequest {
    const header_end = findHeaderEnd(bytes) orelse return error.IncompleteRequest;
    var lines = std.mem.splitScalar(u8, bytes[0..header_end], '\n');
    const req_line = std.mem.trim(u8, lines.next() orelse return error.IncompleteRequest, " \r\t");
    var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
    const method = parts.next() orelse return error.InvalidMethod;
    const raw_path = parts.next() orelse return error.InvalidMethod;
    if (!std.mem.eql(u8, method, "POST")) return error.InvalidMethod;
    const query_state = parseQueryState(raw_path);
    if (!std.mem.eql(u8, query_state.clean_path, "/auth/ws-ticket")) return error.InvalidMethod;
    if (query_state.has_query_token) return error.QueryTokenDisabled;

    var state: ParseState = .{ .wants_observer = query_state.wants_observer };
    parseAllHeaders(&state, &lines);
    try ws_policy.checkOriginAndFetchSite(state.origin, state.sec_fetch_site, policy);
    if (!ws_policy.isHostAllowed(state.host, policy.allow_hosts)) return error.InvalidHost;
    return .{ .bearer_token = state.bearer_token, .wants_observer = state.wants_observer };
}

fn validateUpgradeState(state: ParseState, policy: Policy) Error!void {
    if (!state.is_ws) return error.InvalidUpgrade;
    if (!state.conn_upgrade) return error.InvalidConnection;
    const found_key = state.key orelse return error.MissingKey;
    if (found_key.len == 0 or found_key.len > max_key_len) return error.InvalidKey;
    if (state.has_version and !state.ver_13) return error.UnsupportedVersion;
    try ws_policy.checkOriginAndFetchSite(state.origin, state.sec_fetch_site, policy);
    if (!ws_policy.isHostAllowed(state.host, policy.allow_hosts)) return error.InvalidHost;
}

const ParseState = struct {
    key: ?[]const u8 = null,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    sec_fetch_site: ?[]const u8 = null,
    bearer_token: ?[]const u8 = null,
    ws_ticket: ?[]const u8 = null,
    selected_protocol: ?[]const u8 = null,
    wants_observer: bool = false,
    is_ws: bool = false,
    conn_upgrade: bool = false,
    ver_13: bool = false,
    has_version: bool = false,
};

const QueryState = struct {
    clean_path: []const u8,
    token: ?[]const u8 = null,
    has_query_token: bool = false,
    ticket: ?[]const u8 = null,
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
        if (std.mem.eql(u8, k, "token")) {
            out.has_query_token = true;
            if (v.len > 0) out.token = v;
        } else if (std.mem.eql(u8, k, "ticket") and v.len > 0) {
            out.ticket = v;
        } else if (std.mem.eql(u8, k, "role") and std.mem.eql(u8, v, "observer")) {
            out.wants_observer = true;
        }
    }
    return out;
}

fn parseAllHeaders(state: *ParseState, lines: *std.mem.SplitIterator(u8, .scalar)) void {
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len == 0) break;
        parseHeaderLine(state, trimmed);
    }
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
        parseSecurityHeader(state, name, val);
    }
}

fn parseSecurityHeader(state: *ParseState, name: []const u8, val: []const u8) void {
    if (std.ascii.eqlIgnoreCase(name, "host")) {
        state.host = val;
    } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
        state.origin = val;
    } else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-site")) {
        state.sec_fetch_site = val;
    } else if (std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol")) {
        parseWsProtocolHeader(state, val);
    } else if (std.ascii.eqlIgnoreCase(name, "authorization") and val.len > 7) {
        if (std.ascii.eqlIgnoreCase(val[0..7], "Bearer ")) {
            const tok = std.mem.trim(u8, val[7..], " \t");
            if (tok.len > 0) state.bearer_token = tok;
        }
    }
}

fn parseWsProtocolHeader(state: *ParseState, val: []const u8) void {
    var it = std.mem.tokenizeAny(u8, val, ", \t");
    while (it.next()) |proto| {
        applyWsProtocolToken(state, proto);
    }
}

fn applyWsProtocolToken(state: *ParseState, proto: []const u8) void {
    if (stripPrefix(proto, "ra8-bearer.") orelse stripPrefix(proto, "bearer.")) |tok| {
        if (tok.len > 0 and state.bearer_token == null) state.bearer_token = tok;
        return;
    }
    if (stripPrefix(proto, "ra8-ticket.")) |ticket| {
        if (ticket.len > 0 and state.ws_ticket == null) state.ws_ticket = ticket;
        return;
    }
    if (state.selected_protocol == null and isSafeSubprotocol(proto)) state.selected_protocol = proto;
}

fn stripPrefix(value: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, value, prefix)) value[prefix.len..] else null;
}

fn isSafeSubprotocol(proto: []const u8) bool {
    if (proto.len == 0 or proto.len > 48) return false;
    for (proto) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return true;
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
    return formatResponseWithProtocol(accept_key, null, out);
}

/// Formats HTTP 101 Switching Protocols, echoing an optional non-secret subprotocol.
pub fn formatResponseWithProtocol(
    accept_key: *const [accept_len]u8,
    subprotocol: ?[]const u8,
    out: []u8,
) Error![]const u8 {
    return if (subprotocol) |proto|
        std.fmt.bufPrint(
            out,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n" ++
                "Sec-WebSocket-Protocol: {s}\r\n\r\n",
            .{ accept_key, proto },
        ) catch return error.BufferTooSmall
    else
        std.fmt.bufPrint(
            out,
            "HTTP/1.1 101 Switching Protocols\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\n\r\n",
            .{accept_key},
        ) catch return error.BufferTooSmall;
}

/// Formats HTTP 200 JSON response for `POST /auth/ws-ticket` (no ACAO: *).
pub fn formatTicketResponse(ticket: []const u8, out: []u8) Error![]const u8 {
    var body_buf: [96]u8 = undefined;
    const body = std.fmt.bufPrint(
        &body_buf,
        "{{\"ticket\":\"{s}\",\"expires_in\":15}}",
        .{ticket},
    ) catch return error.BufferTooSmall;
    return std.fmt.bufPrint(
        out,
        "HTTP/1.1 200 OK\r\n" ++
            "Content-Type: application/json\r\n" ++
            "Cache-Control: no-store\r\n" ++
            "Connection: close\r\n" ++
            "Content-Length: {d}\r\n\r\n{s}",
        .{ body.len, body },
    ) catch return error.BufferTooSmall;
}

/// True while `available` is a strict prefix of a special HTTP route line.
pub fn isPartialHttpPrefix(available: []const u8) bool {
    const prefixes = [_][]const u8{
        "GET ",
        "GET /.well-known/oauth-protected-resource ",
        "POST /auth/ws-ticket",
    };
    for (prefixes) |prefix| {
        if (available.len < prefix.len and std.mem.startsWith(u8, prefix, available)) return true;
    }
    return false;
}

const ws_handshake = @This();

test "ws_handshake auto-detection detects HTTP GET vs raw TCP RPC" {
    try std.testing.expect(ws_handshake.isHttpUpgrade("GET / HTTP/1.1\r\n"));
    try std.testing.expect(ws_handshake.isHttpUpgrade("GET /ws HTTP/1.1\r\n"));
    const raw_hello = [_]u8{ 0x0A, 0x00, 0x00, 0x00, 0x01, 0x00, 0x52, 0x38, 0x41, 0x52 };
    try std.testing.expect(!ws_handshake.isHttpUpgrade(&raw_hello));
    try std.testing.expect(!ws_handshake.isHttpUpgrade("POST / HTTP/1.1\r\n"));
    try std.testing.expect(!ws_handshake.isHttpUpgrade(""));
    try std.testing.expect(ws_handshake.isTicketExchange("POST /auth/ws-ticket HTTP/1.1\r\n"));
    try std.testing.expect(!ws_handshake.isTicketExchange("POST /api/action HTTP/1.1\r\n"));
}

test "ws_handshake parses valid RFC 6455 upgrade request" {
    const req_text =
        "GET /ws HTTP/1.1\r\nHost: localhost:8080\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Origin: http://localhost:4200\r\nSec-WebSocket-Version: 13\r\n\r\n";

    const req = try ws_handshake.parseRequest(req_text);
    try std.testing.expectEqualStrings("/ws", req.path);
    try std.testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", req.key);
    try std.testing.expectEqualStrings("http://localhost:4200", req.origin.?);
    try std.testing.expect(req.is_websocket);
    try std.testing.expect(req.connection_upgrade);
    try std.testing.expect(req.version_13);
}

test "ws_handshake computes canonical RFC 6455 Sec-WebSocket-Accept and formats 101" {
    var accept: [ws_handshake.accept_len]u8 = undefined;
    ws_handshake.computeAccept("dGhlIHNhbXBsZSBub25jZQ==", &accept);
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);

    var resp_buf: [ws_handshake.response_buf_size]u8 = undefined;
    const resp = try ws_handshake.formatResponse(&accept, &resp_buf);
    try std.testing.expect(std.mem.startsWith(u8, resp, "HTTP/1.1 101 Switching Protocols\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, resp, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, resp, "\r\n\r\n"));
}

test "ws_handshake validates permitted and rejected origins, hosts, and Sec-Fetch-Site" {
    try std.testing.expect(isOriginAllowed(null));
    try std.testing.expect(isOriginAllowed("http://localhost:4200"));
    try std.testing.expect(isOriginAllowed("http://127.0.0.1:4200"));
    try std.testing.expect(isOriginAllowed("http://[::1]:4200"));
    try std.testing.expect(!isOriginAllowed("null"));
    try std.testing.expect(!isOriginAllowed(""));
    try std.testing.expect(!isOriginAllowed("http://evil.com"));
    try std.testing.expect(!isOriginAllowed("http://localhost.evil.com"));
    try std.testing.expect(!isOriginAllowed("http://localhost:80@evil.com"));
    try std.testing.expect(!isOriginAllowed("http://localhost:0"));
    try std.testing.expect(isHostAllowed("localhost:4567", &.{}));
    try std.testing.expect(!isHostAllowed("attacker.com:4567", &.{}));
    try std.testing.expect(isHostAllowed("emu.example.internal:8443", &.{"emu.example.internal"}));
}

test "ws_handshake handles case-insensitive headers and rejects Origin: null / spoofed Host / cross-site" {
    const req_text =
        "GET / HTTP/1.1\r\nhost: localhost:8080\r\nupgrade: WebSocket\r\n" ++
        "connection: keep-alive, Upgrade\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    const req = try ws_handshake.parseRequest(req_text);
    try std.testing.expect(req.is_websocket and req.connection_upgrade);

    const origin_null =
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nOrigin: null\r\n\r\n";
    try std.testing.expectError(error.ForbiddenOrigin, ws_handshake.parseRequest(origin_null));

    const bad_host =
        "GET /rpc HTTP/1.1\r\nHost: attacker.com:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    try std.testing.expectError(error.InvalidHost, ws_handshake.parseRequest(bad_host));

    const cross_site =
        "GET /rpc HTTP/1.1\r\nHost: 127.0.0.1:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Origin: http://localhost:4200\r\nSec-Fetch-Site: cross-site\r\n\r\n";
    try std.testing.expectError(error.ForbiddenOrigin, ws_handshake.parseRequest(cross_site));

    const allow_hosts = [_][]const u8{"emu.example.internal"};
    const allowed_cross =
        "GET /rpc HTTP/1.1\r\nHost: emu.example.internal:8443\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Origin: https://emu.example.internal\r\nSec-Fetch-Site: cross-site\r\n\r\n";
    const ok = try ws_handshake.parseRequestWithPolicy(allowed_cross, .{ .allow_hosts = &allow_hosts });
    try std.testing.expectEqualStrings("emu.example.internal:8443", ok.host.?);
}

test "ws_handshake error rejection and deprecated ?token= / Sec-WebSocket-Protocol" {
    try std.testing.expectError(error.IncompleteRequest, ws_handshake.parseRequest("GET / HTTP/1.1\r\n"));
    try std.testing.expectError(error.InvalidMethod, ws_handshake.parseRequest("POST / HTTP/1.1\r\n\r\n"));
    try std.testing.expectError(
        error.MissingKey,
        ws_handshake.parseRequest("GET / HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n"),
    );

    const raw_q =
        "GET /rpc?token=qtok-99&role=observer HTTP/1.1\r\nHost: localhost:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    try std.testing.expectError(error.QueryTokenDisabled, ws_handshake.parseRequest(raw_q));
    const req_q = try ws_handshake.parseRequestWithPolicy(raw_q, .{ .allow_legacy_query_token = true });
    try std.testing.expectEqualStrings("qtok-99", req_q.bearer_token.?);
    try std.testing.expect(req_q.wants_observer);

    const raw_proto =
        "GET /rpc HTTP/1.1\r\nHost: localhost:4567\r\nUpgrade: websocket\r\n" ++
        "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Sec-WebSocket-Protocol: ra8-rpc, ra8-bearer.proto-tok\r\n\r\n";
    const req_proto = try ws_handshake.parseRequest(raw_proto);
    try std.testing.expectEqualStrings("proto-tok", req_proto.bearer_token.?);
    try std.testing.expectEqualStrings("ra8-rpc", req_proto.selected_protocol.?);

    var accept: [ws_handshake.accept_len]u8 = undefined;
    ws_handshake.computeAccept(req_proto.key, &accept);
    var resp_buf: [ws_handshake.response_buf_size]u8 = undefined;
    const resp = try ws_handshake.formatResponseWithProtocol(&accept, req_proto.selected_protocol, &resp_buf);
    try std.testing.expect(std.mem.indexOf(u8, resp, "Sec-WebSocket-Protocol: ra8-rpc\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "proto-tok") == null);
}
