//! Host/Origin/Sec-Fetch-Site/CSRF and bind-address security checks for
//! `ra8.web` (`RA8EMU-1615`).
const std = @import("std");

const http = @import("http.zig");

pub const HostCheck = enum { ok, missing, forbidden };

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

pub fn isLoopbackHost(host: []const u8) bool {
    const host_only = stripValidPort(host) orelse return false;
    return std.ascii.eqlIgnoreCase(host_only, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host_only, "localhost") or
        std.ascii.eqlIgnoreCase(host_only, "[::1]");
}

fn stripValidPort(host: []const u8) ?[]const u8 {
    if (host.len == 0) return null;
    if (host[0] == '[') {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return null;
        if (end + 1 < host.len) {
            if (host[end + 1] != ':') return null;
            _ = std.fmt.parseInt(u16, host[end + 2 ..], 10) catch return null;
        }
        return host[0 .. end + 1];
    }
    if (std.mem.indexOfScalar(u8, host, ':')) |colon| {
        _ = std.fmt.parseInt(u16, host[colon + 1 ..], 10) catch return null;
        return host[0..colon];
    }
    return host;
}

fn matchesAnyIgnoreCase(needle: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(needle, item)) return true;
    }
    return false;
}

fn matchesBoundIp(host: []const u8, bound_addr: std.Io.net.IpAddress) bool {
    const host_only = stripValidPort(host) orelse return false;
    const trimmed = if (host_only.len >= 2 and host_only[0] == '[' and host_only[host_only.len - 1] == ']')
        host_only[1 .. host_only.len - 1]
    else
        host_only;
    const parsed = std.Io.net.IpAddress.parse(trimmed, bound_addr.getPort()) catch return false;
    return switch (bound_addr) {
        .ip4 => |bv4| switch (parsed) {
            .ip4 => |pv4| std.mem.eql(u8, &bv4.bytes, &pv4.bytes),
            .ip6 => false,
        },
        .ip6 => |bv6| switch (parsed) {
            .ip6 => |pv6| std.mem.eql(u8, &bv6.bytes, &pv6.bytes),
            .ip4 => false,
        },
    };
}

pub fn validateHost(
    host_opt: ?[]const u8,
    bound_addr: std.Io.net.IpAddress,
    allowed_hosts: []const []const u8,
) HostCheck {
    const host = host_opt orelse return .missing;
    if (host.len == 0) return .missing;
    if (allowed_hosts.len > 0) {
        return if (matchesAnyIgnoreCase(host, allowed_hosts)) .ok else .forbidden;
    }
    if (isLoopbackHost(host)) return .ok;
    if (!isLoopbackAddress(bound_addr) and matchesBoundIp(host, bound_addr)) return .ok;
    return .forbidden;
}

pub fn hasQueryTokenParam(query: []const u8) bool {
    if (query.len == 0) return false;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        if (std.ascii.eqlIgnoreCase(pair[0..eq], "token")) return true;
    }
    return false;
}

fn isCleanOrigin(origin: []const u8) bool {
    if (origin.len == 0 or std.ascii.eqlIgnoreCase(origin, "null")) return false;
    for (origin) |c| {
        if (c <= 0x20 or c >= 0x7f) return false;
    }
    return true;
}

fn extractOriginHost(origin: []const u8) ?[]const u8 {
    const rest = if (std.mem.startsWith(u8, origin, "http://"))
        origin["http://".len..]
    else if (std.mem.startsWith(u8, origin, "https://"))
        origin["https://".len..]
    else
        return null;
    if (rest.len == 0 or std.mem.indexOfAny(u8, rest, "/?#@ \t\r\n") != null) return null;
    return rest;
}

/// Enforce Origin and Sec-Fetch-Site CSRF defenses on state-changing routes.
pub fn validateCsrf(
    req: *const http.ParsedRequest,
    bound_addr: std.Io.net.IpAddress,
    allowed_hosts: []const []const u8,
    allowed_origins: []const []const u8,
) bool {
    if (req.headerValue("Sec-Fetch-Site")) |sfs| {
        if (!std.ascii.eqlIgnoreCase(sfs, "same-origin")) return false;
    }
    const origin = req.headerValue("Origin") orelse return true;
    if (!isCleanOrigin(origin)) return false;
    if (allowed_origins.len > 0) return matchesAnyIgnoreCase(origin, allowed_origins);
    const origin_host = extractOriginHost(origin) orelse return false;
    if (validateHost(origin_host, bound_addr, allowed_hosts) != .ok) return false;
    if (req.headerValue("Host")) |req_host| {
        if (!std.ascii.eqlIgnoreCase(origin_host, req_host)) return false;
    }
    return true;
}

test "web http_security validates loopback, Host, query token, and CSRF headers" {
    const lo4 = try std.Io.net.IpAddress.parse("127.0.0.1", 8080);
    const any4 = try std.Io.net.IpAddress.parse("0.0.0.0", 8080);
    const lo6 = try std.Io.net.IpAddress.parse("::1", 8080);
    try std.testing.expect(isLoopbackAddress(lo4));
    try std.testing.expect(isLoopbackAddress(lo6));
    try std.testing.expect(!isLoopbackAddress(any4));

    try std.testing.expectEqual(HostCheck.missing, validateHost(null, lo4, &.{}));
    try std.testing.expectEqual(HostCheck.ok, validateHost("127.0.0.1:8080", lo4, &.{}));
    try std.testing.expectEqual(HostCheck.ok, validateHost("localhost", lo4, &.{}));
    try std.testing.expectEqual(HostCheck.forbidden, validateHost("evil.example", lo4, &.{}));
    try std.testing.expectEqual(HostCheck.ok, validateHost("wb.example.com", any4, &.{"wb.example.com"}));

    try std.testing.expect(hasQueryTokenParam("token=abc"));
    try std.testing.expect(hasQueryTokenParam("foo=1&TOKEN=secret"));
    try std.testing.expect(!hasQueryTokenParam("after=5"));

    const evil_origin = try http.parseRequestHead(
        "POST /api/reboot HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: https://evil.example",
    );
    try std.testing.expect(!validateCsrf(&evil_origin, lo4, &.{}, &.{}));

    const cross_sfs = try http.parseRequestHead(
        "POST /api/reboot HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nSec-Fetch-Site: cross-site",
    );
    try std.testing.expect(!validateCsrf(&cross_sfs, lo4, &.{}, &.{}));

    const ok_same = try http.parseRequestHead(
        "POST /api/reboot HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: http://127.0.0.1:8080\r\nSec-Fetch-Site: same-origin",
    );
    try std.testing.expect(validateCsrf(&ok_same, lo4, &.{}, &.{}));
}
