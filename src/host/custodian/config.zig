//! Configuration and validation for the bench custodian HTTP client.
const std = @import("std");

pub const max_token_bytes: usize = 4096;
pub const max_why_bytes: usize = 500;
pub const default_class: []const u8 = "human";
pub const default_why: []const u8 = "ra8-emulator hardware reservation";
pub const default_duration_seconds: i64 = 1800;
pub const default_timeout_ms: u32 = 5000;
pub const default_grant_wait_ms: u32 = 5000;
pub const default_poll_interval_ms: u32 = 50;

pub const Config = struct {
    url: []const u8,
    token: ?[]const u8 = null,
    ca_file: ?[]const u8 = null,
    cert_file: ?[]const u8 = null,
    key_file: ?[]const u8 = null,
    neutral_helper: ?[]const u8 = null,
    class: []const u8 = default_class,
    why: []const u8 = default_why,
    duration_seconds: i64 = default_duration_seconds,
    timeout_ms: u32 = default_timeout_ms,
    grant_wait_ms: u32 = default_grant_wait_ms,
    poll_interval_ms: u32 = default_poll_interval_ms,

    pub fn usesMtls(self: Config) bool {
        return self.cert_file != null and self.key_file != null;
    }

    pub fn baseUrl(self: Config) []const u8 {
        return normalizeBaseUrl(self.url);
    }
};

pub fn normalizeBaseUrl(url: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, url, "/")) url[0 .. url.len - 1] else url;
}

pub fn validate(cfg: Config) !void {
    try validateOriginUrl(cfg.url);
    try validateTlsOptions(cfg);
    try validateToken(cfg.token);
    try validateClassAndDuration(cfg.class, cfg.duration_seconds);
    try validateWhy(cfg.why);
    if (cfg.neutral_helper) |helper| try validatePath(helper);
    if (cfg.timeout_ms == 0 or cfg.poll_interval_ms == 0) return error.InvalidCustodianConfig;
}

fn validateOriginUrl(raw: []const u8) !void {
    if (raw.len == 0 or raw.len > 1024 or hasControlOrSpace(raw)) return error.InvalidCustodianConfig;
    const uri = std.Uri.parse(raw) catch return error.InvalidCustodianConfig;
    const is_http = std.mem.eql(u8, uri.scheme, "http");
    const is_https = std.mem.eql(u8, uri.scheme, "https");
    if (!is_http and !is_https) return error.InvalidCustodianConfig;
    const host = uri.host orelse return error.InvalidCustodianConfig;
    if (host.percent_encoded.len == 0) return error.InvalidCustodianConfig;
    if (uri.user != null or uri.password != null) return error.InvalidCustodianConfig;
    if (uri.query != null or uri.fragment != null) return error.InvalidCustodianConfig;
    const path = uri.path.percent_encoded;
    if (path.len != 0 and !std.mem.eql(u8, path, "/")) return error.InvalidCustodianConfig;
}

fn validateTlsOptions(cfg: Config) !void {
    if ((cfg.cert_file == null) != (cfg.key_file == null)) return error.InvalidCustodianConfig;
    if (cfg.ca_file) |ca| try validatePath(ca);
    if (cfg.cert_file) |cert| try validatePath(cert);
    if (cfg.key_file) |key| try validatePath(key);
    if (cfg.usesMtls() and std.mem.startsWith(u8, cfg.url, "https://") and cfg.ca_file == null) {
        return error.InvalidCustodianConfig;
    }
}

fn validateToken(token: ?[]const u8) !void {
    const val = token orelse return;
    if (val.len == 0 or val.len > max_token_bytes) return error.InvalidCustodianConfig;
    for (val) |byte| {
        if (byte <= ' ' or byte >= 0x7f) return error.InvalidCustodianConfig;
    }
}

fn validateClassAndDuration(class: []const u8, duration_seconds: i64) !void {
    const ceiling: i64 = if (std.mem.eql(u8, class, "human"))
        8 * 60 * 60
    else if (std.mem.eql(u8, class, "ci"))
        2 * 60 * 60
    else if (std.mem.eql(u8, class, "agent"))
        60 * 60
    else
        return error.InvalidCustodianConfig;
    if (duration_seconds <= 0 or duration_seconds > ceiling) return error.InvalidCustodianConfig;
}

fn validateWhy(why: []const u8) !void {
    if (why.len == 0 or why.len > max_why_bytes) return error.InvalidCustodianConfig;
    const trimmed = std.mem.trim(u8, why, " \t\r\n");
    if (trimmed.len != why.len) return error.InvalidCustodianConfig;
    for (why) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidCustodianConfig;
    }
}

fn validatePath(path: []const u8) !void {
    if (path.len == 0 or path.len > 4096) return error.InvalidCustodianConfig;
    for (path) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.InvalidCustodianConfig;
    }
}

fn hasControlOrSpace(text: []const u8) bool {
    for (text) |byte| {
        if (byte <= ' ' or byte >= 0x7f) return true;
    }
    return false;
}

pub fn readTokenFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    try validatePath(path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_token_bytes + 64));
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    try validateToken(trimmed);
    return allocator.dupe(u8, trimmed);
}

test "custodian config validates origins TLS pairs class ceilings and token files" {
    try validate(.{ .url = "http://127.0.0.1:8080" });
    try validate(.{ .url = "https://plane.example.internal:8443/" });
    try validate(.{
        .url = "https://plane.example.internal:8443",
        .ca_file = "/etc/ra8/ca.pem",
        .cert_file = "/etc/ra8/client.pem",
        .key_file = "/etc/ra8/client.key",
    });

    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{ .url = "" }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{ .url = "ftp://127.0.0.1:8080" }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "https://plane.example.internal/subpath",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "https://user:pass@plane.example.internal",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "https://plane.example.internal?q=1",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "https://plane.example.internal",
        .cert_file = "/etc/ra8/client.pem",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "https://plane.example.internal",
        .cert_file = "/etc/ra8/client.pem",
        .key_file = "/etc/ra8/client.key",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "http://127.0.0.1:8080",
        .class = "agent",
        .duration_seconds = 3601,
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "http://127.0.0.1:8080",
        .token = "bad\ntoken",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "http://127.0.0.1:8080",
        .why = "line1\nline2",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, validate(.{
        .url = "http://127.0.0.1:8080",
        .ca_file = "/etc/ra8/ca\x07.pem",
    }));
}

test "custodian token file reader trims newlines and rejects empty or control characters" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "good.tok", .data = "  secret-token-123 \r\n" });
    const good_path = try tmp.dir.realPathFileAlloc(io, "good.tok", alloc);
    defer alloc.free(good_path);
    const tok = try readTokenFile(io, alloc, good_path);
    defer alloc.free(tok);
    try std.testing.expectEqualStrings("secret-token-123", tok);

    try tmp.dir.writeFile(io, .{ .sub_path = "empty.tok", .data = "   \n" });
    const empty_path = try tmp.dir.realPathFileAlloc(io, "empty.tok", alloc);
    defer alloc.free(empty_path);
    try std.testing.expectError(error.InvalidCustodianConfig, readTokenFile(io, alloc, empty_path));
}
