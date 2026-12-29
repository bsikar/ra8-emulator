//! HTTP/1.1 header extraction and security checks for Mode 3 Streamable HTTP
//! (`RA8EMU-1509`): `?token=`/`?access_token=` rejection, Host/Origin/Sec-Fetch-Site checks.
const std = @import("std");

pub const ExtractedHeaders = struct {
    target: []const u8,
    method: std.http.Method,
    version: std.http.Version,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    duplicate_origin: bool = false,
    sec_fetch_site: ?[]const u8 = null,
    duplicate_sec_fetch_site: bool = false,
    authorization: ?[]const u8 = null,
    accept: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    session_id: ?[]const u8 = null,
    last_event_id: ?[]const u8 = null,
    protocol_version: ?[]const u8 = null,
};

pub fn extractHeaders(arena: std.mem.Allocator, request: *const std.http.Server.Request) !ExtractedHeaders {
    var out: ExtractedHeaders = .{
        .target = try arena.dupe(u8, request.head.target),
        .method = request.head.method,
        .version = request.head.version,
    };
    var it = request.iterateHeaders();
    while (it.next()) |h| {
        try applyHeader(arena, h.name, h.value, &out);
    }
    return out;
}

fn applyHeader(arena: std.mem.Allocator, name: []const u8, value: []const u8, out: *ExtractedHeaders) !void {
    if (std.ascii.eqlIgnoreCase(name, "host")) {
        out.host = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
        if (out.origin != null) {
            out.duplicate_origin = true;
        } else {
            out.origin = try arena.dupe(u8, value);
        }
    } else if (std.ascii.eqlIgnoreCase(name, "sec-fetch-site")) {
        if (out.sec_fetch_site != null) {
            out.duplicate_sec_fetch_site = true;
        } else {
            out.sec_fetch_site = try arena.dupe(u8, value);
        }
    } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
        out.authorization = try arena.dupe(u8, value);
    } else {
        try applyMcpHeader(arena, name, value, out);
    }
}

fn applyMcpHeader(
    arena: std.mem.Allocator,
    name: []const u8,
    value: []const u8,
    out: *ExtractedHeaders,
) !void {
    if (std.ascii.eqlIgnoreCase(name, "accept")) {
        out.accept = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
        out.content_type = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "mcp-session-id")) {
        out.session_id = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "last-event-id")) {
        out.last_event_id = try arena.dupe(u8, value);
    } else if (std.ascii.eqlIgnoreCase(name, "mcp-protocol-version")) {
        out.protocol_version = try arena.dupe(u8, value);
    }
}

pub fn isSecFetchSiteAllowed(hdrs: ExtractedHeaders) bool {
    if (hdrs.duplicate_sec_fetch_site) return false;
    const raw = hdrs.sec_fetch_site orelse return true;
    if (std.mem.indexOfScalar(u8, raw, ',') != null) return false;
    const trimmed = std.mem.trim(u8, raw, " \t");
    return !std.ascii.eqlIgnoreCase(trimmed, "cross-site");
}

pub fn isLoopbackAddress(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |v4| v4.bytes[0] == 127,
        .ip6 => |v6| isLoopbackV6(v6.bytes),
    };
}

fn isLoopbackV6(bytes: [16]u8) bool {
    const loopback6 = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    if (std.mem.eql(u8, &bytes, &loopback6)) return true;
    const v4_prefix = [12]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    return std.mem.eql(u8, bytes[0..12], &v4_prefix) and bytes[12] == 127;
}

pub fn hasQueryTokenParam(target: []const u8) bool {
    const qmark = std.mem.indexOfScalar(u8, target, '?') orelse return false;
    const after_q = target[qmark + 1 ..];
    const query = if (std.mem.indexOfScalar(u8, after_q, '#')) |hash| after_q[0..hash] else after_q;
    var it = std.mem.splitAny(u8, query, "&;");
    var decoded: [64]u8 = undefined;
    while (it.next()) |pair| {
        const key_raw = if (std.mem.indexOfScalar(u8, pair, '=')) |eq| pair[0..eq] else pair;
        const key = percentDecodeKey(key_raw, &decoded) orelse continue;
        if (std.ascii.eqlIgnoreCase(key, "token") or std.ascii.eqlIgnoreCase(key, "access_token")) {
            return true;
        }
    }
    return false;
}

fn percentDecodeKey(raw: []const u8, buf: []u8) ?[]const u8 {
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < raw.len) {
        if (out_len >= buf.len) return null;
        if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = hexDigit(raw[i + 1]) orelse return null;
            const lo = hexDigit(raw[i + 2]) orelse return null;
            buf[out_len] = (hi << 4) | lo;
            out_len += 1;
            i += 3;
            continue;
        }
        buf[out_len] = raw[i];
        out_len += 1;
        i += 1;
    }
    return buf[0..out_len];
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

pub fn stripQuery(target: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, target, '?')) |qmark| return target[0..qmark];
    return target;
}

pub const HostCheck = enum { ok, missing, forbidden };

pub fn validateHost(
    host_opt: ?[]const u8,
    version: std.http.Version,
    allowed_hosts: []const []const u8,
    public_url: ?[]const u8,
) HostCheck {
    const host = host_opt orelse return if (version == .@"HTTP/1.1") .missing else .ok;
    if (host.len == 0) return .missing;
    if (allowed_hosts.len > 0) {
        for (allowed_hosts) |allowed| {
            if (std.ascii.eqlIgnoreCase(host, allowed)) return .ok;
        }
        return .forbidden;
    }
    if (isLoopbackHost(host)) return .ok;
    if (public_url) |u| {
        if (extractUrlHost(u)) |pub_host| {
            if (std.ascii.eqlIgnoreCase(host, pub_host)) return .ok;
        }
    }
    return .forbidden;
}

fn isCleanOrigin(origin: []const u8) bool {
    if (origin.len == 0 or std.ascii.eqlIgnoreCase(origin, "null")) return false;
    for (origin) |c| {
        if (c <= 0x20 or c == 0x7F) return false;
    }
    return true;
}

fn matchesAnyIgnoreCase(needle: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(needle, item)) return true;
    }
    return false;
}

pub fn validateOrigin(
    origin_opt: ?[]const u8,
    allowed_origins: []const []const u8,
    public_url: ?[]const u8,
) bool {
    const origin = origin_opt orelse return true;
    if (!isCleanOrigin(origin)) return false;
    if (allowed_origins.len > 0) return matchesAnyIgnoreCase(origin, allowed_origins);
    if (isLoopbackOrigin(origin)) return true;
    const u = public_url orelse return false;
    const pub_origin = extractUrlOrigin(u) orelse return false;
    return std.ascii.eqlIgnoreCase(origin, pub_origin);
}

fn isValidPort(port_str: []const u8) bool {
    if (port_str.len == 0 or port_str.len > 5) return false;
    if (port_str.len > 1 and port_str[0] == '0') return false;
    var val: u32 = 0;
    for (port_str) |c| {
        if (c < '0' or c > '9') return false;
        val = val * 10 + (c - '0');
    }
    return val >= 1 and val <= 65535;
}

pub fn isLoopbackHost(host: []const u8) bool {
    if (host.len == 0) return false;
    var host_only = host;
    if (host[0] == '[') {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        host_only = host[0 .. end + 1];
        if (end + 1 < host.len) {
            if (host[end + 1] != ':' or !isValidPort(host[end + 2 ..])) return false;
        }
    } else if (std.mem.indexOfScalar(u8, host, ':')) |colon| {
        host_only = host[0..colon];
        if (!isValidPort(host[colon + 1 ..])) return false;
    }
    return std.ascii.eqlIgnoreCase(host_only, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host_only, "localhost") or
        std.ascii.eqlIgnoreCase(host_only, "[::1]");
}

fn isLoopbackOrigin(origin: []const u8) bool {
    const rest = if (std.mem.startsWith(u8, origin, "http://"))
        origin["http://".len..]
    else if (std.mem.startsWith(u8, origin, "https://"))
        origin["https://".len..]
    else
        return false;
    if (std.mem.indexOfAny(u8, rest, "/?#@ \t\r\n") != null) return false;
    return isLoopbackHost(rest);
}

fn extractUrlHost(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const after = url[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    const host = after[0..slash];
    return if (host.len > 0) host else null;
}

fn extractUrlOrigin(url: []const u8) ?[]const u8 {
    const scheme_end = std.mem.indexOf(u8, url, "://") orelse return null;
    const after = url[scheme_end + 3 ..];
    const slash = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    return if (slash > 0) url[0 .. scheme_end + 3 + slash] else null;
}

pub fn isJsonContentType(content_type: ?[]const u8) bool {
    const ct = content_type orelse return false;
    const semi = std.mem.indexOfScalar(u8, ct, ';') orelse ct.len;
    const media = std.mem.trim(u8, ct[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(media, "application/json");
}

pub fn acceptContains(accept: ?[]const u8, needle: []const u8) bool {
    const a = accept orelse return false;
    var it = std.mem.splitScalar(u8, a, ',');
    while (it.next()) |part| {
        const semi = std.mem.indexOfScalar(u8, part, ';') orelse part.len;
        const media = std.mem.trim(u8, part[0..semi], " \t");
        if (std.ascii.eqlIgnoreCase(media, needle)) return true;
    }
    return false;
}

pub fn formatJsonError(buf: []u8, reason: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeJsonError(&w, reason) catch return "{\"error\":\"unauthorized\"}";
    return w.buffered();
}

fn writeJsonError(w: *std.Io.Writer, reason: []const u8) !void {
    try w.writeAll("{\"error\":\"");
    for (reason) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeAll("\"}");
}

pub fn sendSimple(request: *std.http.Server.Request, status: std.http.Status, body: []const u8) !bool {
    request.head.expect = null;
    try request.respond(body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
        },
    });
    return false;
}

pub fn sendUnauthorized(
    request: *std.http.Server.Request,
    www_authenticate: []const u8,
    reason: []const u8,
) !bool {
    request.head.expect = null;
    var body_buf: [256]u8 = undefined;
    const body = formatJsonError(&body_buf, reason);
    try request.respond(body, .{
        .status = .unauthorized,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "www-authenticate", .value = www_authenticate },
        },
    });
    return false;
}

test "http_security rejects query token, access_token, percent-encoded token, Origin null, and bad Host/port" {
    try std.testing.expect(hasQueryTokenParam("/mcp?token=abc"));
    try std.testing.expect(hasQueryTokenParam("/mcp?access_token=abc"));
    try std.testing.expect(hasQueryTokenParam("/mcp?%74oken=abc"));
    try std.testing.expect(hasQueryTokenParam("/mcp?foo=1&%61ccess_%74oken=xyz"));
    try std.testing.expect(hasQueryTokenParam("/mcp?foo=1;token=abc"));
    try std.testing.expect(!hasQueryTokenParam("/mcp?foo=bar"));
    try std.testing.expect(!validateOrigin("null", &.{}, null));
    try std.testing.expect(validateOrigin("http://127.0.0.1:8765", &.{}, null));
    try std.testing.expect(validateOrigin("https://mcp.example.com", &.{}, "https://mcp.example.com/mcp"));
    try std.testing.expectEqual(HostCheck.ok, validateHost("127.0.0.1:8765", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(HostCheck.forbidden, validateHost("127.0.0.1:+8765", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(HostCheck.forbidden, validateHost("127.0.0.1:0", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(HostCheck.forbidden, validateHost("127.0.0.1:08765", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(HostCheck.forbidden, validateHost("127.0.0.1:8_765", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(HostCheck.forbidden, validateHost("evil.example", .@"HTTP/1.1", &.{}, null));
    try std.testing.expectEqual(
        HostCheck.ok,
        validateHost("mcp.example.com", .@"HTTP/1.1", &.{}, "https://mcp.example.com/mcp"),
    );
}

test "http_security enforces strict Content-Type, duplicate Sec-Fetch-Site, and JSON-escaped errors" {
    try std.testing.expect(isJsonContentType("application/json"));
    try std.testing.expect(isJsonContentType("Application/JSON; charset=utf-8"));
    try std.testing.expect(!isJsonContentType("text/plain; x=application/json"));
    try std.testing.expect(!isJsonContentType("application/json-evil"));
    try std.testing.expect(!isJsonContentType(null));

    try std.testing.expect(acceptContains("application/json, text/event-stream;q=0.9", "text/event-stream"));
    try std.testing.expect(!acceptContains("text/plain; x=text/event-stream", "text/event-stream"));

    try std.testing.expect(isSecFetchSiteAllowed(.{
        .target = "/mcp",
        .method = .POST,
        .version = .@"HTTP/1.1",
        .sec_fetch_site = "same-origin",
    }));
    try std.testing.expect(!isSecFetchSiteAllowed(.{
        .target = "/mcp",
        .method = .POST,
        .version = .@"HTTP/1.1",
        .sec_fetch_site = "same-origin",
        .duplicate_sec_fetch_site = true,
    }));
    try std.testing.expect(!isSecFetchSiteAllowed(.{
        .target = "/mcp",
        .method = .POST,
        .version = .@"HTTP/1.1",
        .sec_fetch_site = "cross-site, same-origin",
    }));

    var buf: [128]u8 = undefined;
    const escaped = formatJsonError(&buf, "bad \"tok\"\\\n\x01");
    try std.testing.expectEqualStrings("{\"error\":\"bad \\\"tok\\\"\\\\\\n\\u0001\"}", escaped);
}
