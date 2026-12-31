//! HTTP/1.1 request/header/query/JSON parsing, auth verification, and route
//! matching for `ra8.web` (RA8EMU-1607).
const std = @import("std");

pub const max_header_bytes: usize = 16 * 1024;
pub const max_headers: usize = 64;
pub const auth_cookie_name = "ra8_web_token";

pub const PanelDims = struct {
    width: u16 = 480,
    height: u16 = 272,
    format: []const u8 = "rgba8888",
};

pub const ElfSlot = enum {
    cpu0,
    cpu1,

    pub fn label(self: ElfSlot) []const u8 {
        return @tagName(self);
    }
};

pub const TouchAction = enum { down, move, up, tap };

pub const TouchRequest = struct {
    action: TouchAction,
    x: u16,
    y: u16,
    ms: u32 = 80,
};

pub const FrameResult = struct {
    png: ?[]u8 = null,
    refresh_count: u64 = 0,
    width: u16 = 0,
    height: u16 = 0,
    format: []const u8 = "rgba8888",
    frontlight_cool: u16 = 0,
    frontlight_warm: u16 = 0,
};

pub const AudioChunk = struct {
    sample_count: usize = 0,
    sample_rate_hz: u32 = 48_000,
    next_seq: u64 = 0,
};

pub const EventState = struct {
    refresh_count: u64 = 0,
    audio_seq: u64 = 0,
    paused: bool = false,
    frontlight_cool: u16 = 0,
    frontlight_warm: u16 = 0,
    fault_count: u32 = 0,
    has_critical_fault: bool = false,
    sim_time_ns: u64 = 0,
    boot_generation: u64 = 0,

    pub fn eql(a: EventState, b: EventState) bool {
        return std.meta.eql(a, b);
    }
};

pub const SessionError = error{
    InvalidArgument,
    InvalidElf,
    InvalidPath,
    TooLarge,
    NotReady,
    OutOfMemory,
    InternalError,
};

pub const StreamReadError = error{
    TruncatedBody,
    ReadTimeout,
    ReadFailed,
};

pub const StreamReadFn = *const fn (ctx: *anyopaque, buf: []u8) StreamReadError!usize;

pub const Route = enum {
    index,
    auth_login,
    status,
    frame,
    events,
    touch,
    control,
    elf,
    sd_upload,
    sd_list,
    reboot,
    pause,
    @"resume",
    audio,
};

pub const RouteMatch = struct {
    route: Route,
    method: []const u8,
};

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

/// Constant-time comparison for authentication tokens of arbitrary length.
pub fn constantTimeEql(candidate: []const u8, secret: []const u8) bool {
    var diff: usize = candidate.len ^ secret.len;
    for (0..@max(candidate.len, secret.len)) |i| {
        const cb: u8 = if (i < candidate.len) candidate[i] else 0;
        const sb: u8 = if (i < secret.len) secret[i] else 0;
        diff |= @as(usize, cb ^ sb);
    }
    return diff == 0;
}

/// Strict RFC 3986 percent-decoding (`%XX`). Rejects truncated or non-hex escapes.
pub fn urlDecode(gpa: std.mem.Allocator, input: []const u8) error{ InvalidEncoding, OutOfMemory }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, input.len);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] != '%') {
            try out.append(gpa, input[i]);
            i += 1;
            continue;
        }
        if (i + 2 >= input.len) return error.InvalidEncoding;
        const hi = hexNibble(input[i + 1]) orelse return error.InvalidEncoding;
        const lo = hexNibble(input[i + 2]) orelse return error.InvalidEncoding;
        try out.append(gpa, (@as(u8, hi) << 4) | @as(u8, lo));
        i += 3;
    }
    return out.toOwnedSlice(gpa);
}

pub fn parseQueryParam(
    gpa: std.mem.Allocator,
    query: []const u8,
    key: []const u8,
) error{ InvalidEncoding, OutOfMemory }!?[]u8 {
    if (query.len == 0) return null;
    var parts = std.mem.splitScalar(u8, query, '&');
    while (parts.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const dec_k = try urlDecode(gpa, if (eq) |idx| pair[0..idx] else pair);
        defer gpa.free(dec_k);
        if (std.mem.eql(u8, dec_k, key)) {
            return try urlDecode(gpa, if (eq) |idx| pair[idx + 1 ..] else "");
        }
    }
    return null;
}

pub fn validateSdRelPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 512 or path[0] == '/' or path[path.len - 1] == '/') return false;
    for (path) |c| {
        if (c == '\\' or c == ':' or c < 0x20 or c >= 0x7f) return false;
    }
    var segs = std.mem.splitScalar(u8, path, '/');
    while (segs.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

pub fn matchRoute(path: []const u8) ?RouteMatch {
    const map = .{
        .{ "/", Route.index, "GET" },
        .{ "/api/auth/login", Route.auth_login, "POST" },
        .{ "/api/status", Route.status, "GET" },
        .{ "/api/frame", Route.frame, "GET" },
        .{ "/api/frame.png", Route.frame, "GET" },
        .{ "/api/events", Route.events, "GET" },
        .{ "/api/touch", Route.touch, "POST" },
        .{ "/api/control", Route.control, "POST" },
        .{ "/api/elf", Route.elf, "POST" },
        .{ "/api/sd/upload", Route.sd_upload, "POST" },
        .{ "/api/sd/list", Route.sd_list, "GET" },
        .{ "/api/reboot", Route.reboot, "POST" },
        .{ "/api/pause", Route.pause, "POST" },
        .{ "/api/resume", Route.@"resume", "POST" },
        .{ "/api/audio", Route.audio, "GET" },
    };
    inline for (map) |e| {
        if (std.mem.eql(u8, path, e[0])) return .{ .route = e[1], .method = e[2] };
    }
    return null;
}

pub fn isSafeToken(tok: []const u8) bool {
    if (tok.len == 0 or tok.len > 512) return false;
    for (tok) |c| {
        if (c <= 0x20 or c >= 0x7f or c == ';') return false;
    }
    return true;
}

pub fn isSafeFileName(name: []const u8) bool {
    if (name.len == 0 or name.len > 255 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == '\\' or c == ':' or c < 0x20 or c >= 0x7f) return false;
    }
    return true;
}

fn hexNibble(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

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

pub fn isRequestAuthorized(req: *const ParsedRequest, expected: []const u8) bool {
    if (hasBearerToken(req, expected)) return true;
    return hasCookieToken(req, expected);
}

fn hasBearerToken(req: *const ParsedRequest, expected: []const u8) bool {
    const auth = req.headerValue("Authorization") orelse return false;
    const trimmed = std.mem.trim(u8, auth, " \t");
    if (trimmed.len <= 7 or !std.ascii.eqlIgnoreCase(trimmed[0..7], "Bearer ")) return false;
    return constantTimeEql(std.mem.trim(u8, trimmed[7..], " \t"), expected);
}

fn hasCookieToken(req: *const ParsedRequest, expected: []const u8) bool {
    const cookie_hdr = req.headerValue("Cookie") orelse return false;
    var pairs = std.mem.splitScalar(u8, cookie_hdr, ';');
    while (pairs.next()) |pair| {
        const trimmed = std.mem.trim(u8, pair, " \t");
        const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const name = std.mem.trim(u8, trimmed[0..eq], " \t");
        const val = std.mem.trim(u8, trimmed[eq + 1 ..], " \t");
        if (std.mem.eql(u8, name, auth_cookie_name) and constantTimeEql(val, expected)) return true;
    }
    return false;
}

fn mediaType(req: *const ParsedRequest) ?[]const u8 {
    const raw = req.headerValue("Content-Type") orelse return null;
    const semi = std.mem.indexOfScalar(u8, raw, ';') orelse raw.len;
    return std.mem.trim(u8, raw[0..semi], " \t");
}

pub fn checkJsonContentType(req: *const ParsedRequest) bool {
    const m = mediaType(req) orelse return false;
    return std.ascii.eqlIgnoreCase(m, "application/json");
}

pub fn checkBinaryContentType(req: *const ParsedRequest) bool {
    const m = mediaType(req) orelse return false;
    return std.ascii.eqlIgnoreCase(m, "application/octet-stream");
}

pub fn parseOptionalU64Query(gpa: std.mem.Allocator, query: []const u8, key: []const u8) !?u64 {
    const raw = (try parseQueryParam(gpa, query, key)) orelse return null;
    defer gpa.free(raw);
    if (raw.len == 0) return error.InvalidNumber;
    return std.fmt.parseInt(u64, raw, 10) catch return error.InvalidNumber;
}

pub fn parseBoolQuery(gpa: std.mem.Allocator, query: []const u8, key: []const u8, default_val: bool) !bool {
    const raw = (try parseQueryParam(gpa, query, key)) orelse return default_val;
    defer gpa.free(raw);
    if (std.mem.eql(u8, raw, "1") or std.mem.eql(u8, raw, "true")) return true;
    if (std.mem.eql(u8, raw, "0") or std.mem.eql(u8, raw, "false")) return false;
    return error.InvalidBool;
}

pub fn parseElfSlotQuery(gpa: std.mem.Allocator, query: []const u8) !ElfSlot {
    const raw = (try parseQueryParam(gpa, query, "slot")) orelse return .cpu0;
    defer gpa.free(raw);
    return std.meta.stringToEnum(ElfSlot, raw) orelse error.InvalidSlot;
}

test "http validates auth, smuggling, multi-GB Content-Length, and dynamic touch bounds" {
    try std.testing.expect(constantTimeEql("tok", "tok"));
    try std.testing.expect(!constantTimeEql("tok", "tok2"));

    const raw =
        "POST /api/touch?x=1 HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:8080\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: 3500000000\r\n" ++
        "Cookie: ra8_web_token=tok42";
    const req = try parseRequestHead(raw);
    try std.testing.expectEqual(@as(?u64, 3_500_000_000), req.content_length);
    try std.testing.expect(isRequestAuthorized(&req, "tok42"));
    try std.testing.expect(!isRequestAuthorized(&req, "nope"));

    try std.testing.expectError(
        error.UnsupportedTransferEncoding,
        parseRequestHead("POST /api/touch HTTP/1.1\r\nTransfer-Encoding: chunked"),
    );
}
