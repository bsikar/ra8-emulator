//! HTTP/1.1 request-line and header parser for `ra8.web` (`RA8EMU-1607`).
const std = @import("std");

pub const max_header_bytes: usize = 16 * 1024;
pub const max_headers: usize = 64;

pub const HeaderEntry = struct {
    name: []const u8,
    value: []const u8,
};

pub const ParsedRequest = struct {
    method: []const u8,
    path: []const u8,
    query: []const u8,
    headers: [max_headers]HeaderEntry = undefined,
    header_len: usize = 0,
    content_length: ?u64 = null,

    pub fn headerValue(self: *const ParsedRequest, name: []const u8) ?[]const u8 {
        for (self.headers[0..self.header_len]) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }
};

pub const ParseHeadError = error{
    MalformedRequest,
    TooManyHeaders,
    InvalidContentLength,
    DuplicateContentLength,
    DuplicateSecurityHeader,
    UnsupportedTransferEncoding,
};

pub fn parseRequestHead(raw: []const u8) ParseHeadError!ParsedRequest {
    var lines = std.mem.splitSequence(u8, raw, "\r\n");
    const req_line = lines.next() orelse return error.MalformedRequest;
    var out = try parseRequestLine(req_line);
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        try parseHeaderLine(&out, line);
    }
    return out;
}

fn parseRequestLine(req_line: []const u8) ParseHeadError!ParsedRequest {
    if (req_line.len == 0 or req_line.len > 4096) return error.MalformedRequest;
    const sp1 = std.mem.indexOfScalar(u8, req_line, ' ') orelse return error.MalformedRequest;
    const rest = req_line[sp1 + 1 ..];
    const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.MalformedRequest;
    const method = req_line[0..sp1];
    const target = rest[0..sp2];
    const version = rest[sp2 + 1 ..];
    if (!isValidReqParts(method, target, version)) return error.MalformedRequest;
    const qpos = std.mem.indexOfScalar(u8, target, '?');
    return .{
        .method = method,
        .path = if (qpos) |idx| target[0..idx] else target,
        .query = if (qpos) |idx| target[idx + 1 ..] else "",
    };
}

fn isValidReqParts(method: []const u8, target: []const u8, version: []const u8) bool {
    if (method.len == 0 or target.len == 0 or target[0] != '/') return false;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return false;
    for (method) |c| {
        if (c < 'A' or c > 'Z') return false;
    }
    for (target) |c| {
        if (c <= 0x20 or c >= 0x7f) return false;
    }
    return true;
}

fn parseHeaderLine(out: *ParsedRequest, line: []const u8) ParseHeadError!void {
    const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.MalformedRequest;
    const name = line[0..colon];
    if (name.len == 0) return error.MalformedRequest;
    for (name) |c| {
        if (c <= 0x20 or c >= 0x7f) return error.MalformedRequest;
    }
    const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
    for (value) |c| {
        if ((c < 0x20 and c != '\t') or c >= 0x7f) return error.MalformedRequest;
    }
    if (out.header_len >= max_headers) return error.TooManyHeaders;
    if (isSingleSecurityHeader(name) and out.headerValue(name) != null) return error.DuplicateSecurityHeader;
    out.headers[out.header_len] = .{ .name = name, .value = value };
    out.header_len += 1;

    if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) return error.UnsupportedTransferEncoding;
    if (std.ascii.eqlIgnoreCase(name, "Content-Length")) try applyContentLength(out, value);
}

fn isSingleSecurityHeader(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "Host") or
        std.ascii.eqlIgnoreCase(name, "Origin") or
        std.ascii.eqlIgnoreCase(name, "Sec-Fetch-Site") or
        std.ascii.eqlIgnoreCase(name, "Authorization") or
        std.ascii.eqlIgnoreCase(name, "Content-Type");
}

fn applyContentLength(out: *ParsedRequest, value: []const u8) ParseHeadError!void {
    if (out.content_length != null) return error.DuplicateContentLength;
    if (value.len == 0) return error.InvalidContentLength;
    for (value) |c| {
        if (c < '0' or c > '9') return error.InvalidContentLength;
    }
    out.content_length = std.fmt.parseInt(u64, value, 10) catch return error.InvalidContentLength;
}

test "parseRequestHead parses headers and rejects smuggling" {
    const req = try parseRequestHead("GET /api/status HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0");
    try std.testing.expectEqualStrings("/api/status", req.path);
    try std.testing.expectEqual(@as(?u64, 0), req.content_length);
    try std.testing.expectError(
        error.UnsupportedTransferEncoding,
        parseRequestHead("POST /api/touch HTTP/1.1\r\nTransfer-Encoding: chunked"),
    );
}
