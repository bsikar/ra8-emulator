//! HTTP origin, host, Sec-Fetch-Site, and error response policy for WebSocket
//! upgrades and `POST /auth/ws-ticket` (RA8EMU-1503).
const std = @import("std");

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
    InvalidHost,
    QueryTokenDisabled,
    BufferTooSmall,
};

pub const bad_request_response =
    "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
pub const unauthorized_response =
    "HTTP/1.1 401 Unauthorized\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
pub const forbidden_response =
    "HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
pub const not_found_response =
    "HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
pub const misdirected_response =
    "HTTP/1.1 421 Misdirected Request\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
pub const too_many_requests_response =
    "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 60\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
pub const service_unavailable_response =
    "HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";

/// Security policy governing HTTP/WS upgrade and ticket exchange validation.
pub const Policy = struct {
    allow_hosts: []const []const u8 = &.{},
};

/// Map a handshake parse error to an explicit HTTP error response (never emits ACAO: *).
pub fn errorResponse(err: Error) []const u8 {
    return switch (err) {
        error.ForbiddenOrigin => forbidden_response,
        error.InvalidHost => misdirected_response,
        error.QueryTokenDisabled => bad_request_response,
        else => bad_request_response,
    };
}

/// Validates HTTP `Host` against loopback literals (`localhost`, `127.0.0.1`, `[::1]`)
/// and any explicit `--allow-host` FQDNs.
pub fn isHostAllowed(host_opt: ?[]const u8, allow_hosts: []const []const u8) bool {
    const host = host_opt orelse return false;
    if (host.len == 0) return false;
    const loopback_hosts = [_][]const u8{ "localhost", "127.0.0.1", "[::1]" };
    for (loopback_hosts) |allowed| {
        if (matchesHostName(host, allowed)) return true;
    }
    for (allow_hosts) |allowed| {
        if (allowed.len > 0 and matchesHostName(host, allowed)) return true;
    }
    return false;
}

pub const OriginClass = enum { allowed_default, allowed_explicit, forbidden };

pub fn classifyOrigin(origin: ?[]const u8, allow_hosts: []const []const u8) OriginClass {
    const org = origin orelse return .allowed_default;
    if (org.len == 0 or std.ascii.eqlIgnoreCase(org, "null")) return .forbidden;
    const rest = stripHttpScheme(org) orelse return .forbidden;
    const loopback_hosts = [_][]const u8{ "localhost", "127.0.0.1", "[::1]" };
    for (loopback_hosts) |allowed| {
        if (matchesHostName(rest, allowed)) return .allowed_default;
    }
    for (allow_hosts) |allowed| {
        if (allowed.len > 0 and matchesHostName(rest, allowed)) return .allowed_explicit;
    }
    return .forbidden;
}

pub fn checkOriginAndFetchSite(origin: ?[]const u8, sec_fetch_site: ?[]const u8, policy: Policy) Error!void {
    const origin_class = classifyOrigin(origin, policy.allow_hosts);
    if (origin_class == .forbidden) return error.ForbiddenOrigin;
    if (sec_fetch_site) |site| {
        if (std.ascii.eqlIgnoreCase(site, "cross-site") and origin_class != .allowed_explicit) {
            return error.ForbiddenOrigin;
        }
    }
}

fn stripHttpScheme(org: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, org, "http://")) return org["http://".len..];
    if (std.mem.startsWith(u8, org, "https://")) return org["https://".len..];
    return null;
}

fn isValidPortSuffix(suffix: []const u8) bool {
    if (suffix.len == 0) return true;
    if (suffix[0] != ':') return false;
    const port_str = suffix[1..];
    if (port_str.len == 0 or port_str.len > 5) return false;
    return (std.fmt.parseInt(u16, port_str, 10) catch return false) > 0;
}

fn matchesHostName(value: []const u8, candidate: []const u8) bool {
    if (value.len < candidate.len) return false;
    if (!std.ascii.eqlIgnoreCase(value[0..candidate.len], candidate)) return false;
    return isValidPortSuffix(value[candidate.len..]);
}

test "ws_policy rejects Origin: null, bad ports, spoofed Host, and cross-site fetch" {
    try std.testing.expectEqual(OriginClass.allowed_default, classifyOrigin(null, &.{}));
    try std.testing.expectEqual(OriginClass.allowed_default, classifyOrigin("http://localhost:4200", &.{}));
    try std.testing.expectEqual(OriginClass.allowed_default, classifyOrigin("http://[::1]:4200", &.{}));
    try std.testing.expectEqual(OriginClass.forbidden, classifyOrigin("null", &.{}));
    try std.testing.expectEqual(OriginClass.forbidden, classifyOrigin("", &.{}));
    try std.testing.expectEqual(OriginClass.forbidden, classifyOrigin("http://localhost:80@evil.com", &.{}));
    try std.testing.expectEqual(OriginClass.forbidden, classifyOrigin("http://localhost:0", &.{}));
    try std.testing.expect(isHostAllowed("127.0.0.1:4567", &.{}));
    try std.testing.expect(!isHostAllowed("attacker.com:4567", &.{}));
    try std.testing.expectError(
        error.ForbiddenOrigin,
        checkOriginAndFetchSite("http://localhost:4200", "cross-site", .{}),
    );
}
