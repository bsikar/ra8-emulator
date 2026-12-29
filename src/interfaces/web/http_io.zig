//! Socket timeout setup, bounded HTTP header/body readers, and HTTP response
//! writers for `ra8.web` (RA8EMU-1607).
const builtin = @import("builtin");
const std = @import("std");

const http = @import("http.zig");

pub const csp_header_value =
    "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; " ++
    "img-src 'self' data: blob:; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'";

pub const ReadGuard = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    stopping: *const std.atomic.Value(bool),
    deadline: std.Io.Timestamp,
};

pub const BodyReadError = error{
    MissingContentLength,
    PayloadTooLarge,
    TruncatedBody,
    ReadTimeout,
    ReadFailed,
    OutOfMemory,
};

pub fn wakeupAddress(bound: std.Io.net.IpAddress) std.Io.net.IpAddress {
    return switch (bound) {
        .ip4 => |v4| if (std.mem.eql(u8, &v4.bytes, &[_]u8{ 0, 0, 0, 0 }))
            .{ .ip4 = .loopback(v4.port) }
        else
            bound,
        .ip6 => |v6| if (std.mem.allEqual(u8, &v6.bytes, 0))
            .{ .ip6 = .loopback(v6.port) }
        else
            bound,
    };
}

pub fn setSocketTimeouts(stream: std.Io.net.Stream, read_timeout_ms: u32, write_timeout_ms: u32) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    if (comptime !@hasDecl(std.posix, "SOL") or !@hasDecl(std.posix, "SO")) return;
    if (comptime @hasDecl(std.posix.SO, "RCVTIMEO")) {
        const rtv: std.posix.timeval = .{
            .sec = @intCast(read_timeout_ms / 1000),
            .usec = @intCast((read_timeout_ms % 1000) * 1000),
        };
        std.posix.setsockopt(
            stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.RCVTIMEO,
            std.mem.asBytes(&rtv),
        ) catch |err| std.log.debug("web setsockopt failed: {s}", .{@errorName(err)});
    }
    if (comptime @hasDecl(std.posix.SO, "SNDTIMEO")) {
        const stv: std.posix.timeval = .{
            .sec = @intCast(write_timeout_ms / 1000),
            .usec = @intCast((write_timeout_ms % 1000) * 1000),
        };
        std.posix.setsockopt(
            stream.socket.handle,
            std.posix.SOL.SOCKET,
            std.posix.SO.SNDTIMEO,
            std.mem.asBytes(&stv),
        ) catch |err| std.log.debug("web setsockopt failed: {s}", .{@errorName(err)});
    }
}

pub fn waitReadable(g: ReadGuard) error{ ReadTimeout, ReadFailed }!void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi or builtin.os.tag == .freestanding) return;
    while (true) {
        if (g.stopping.load(.acquire)) return error.ReadTimeout;
        const rem_ms = std.Io.Clock.awake.now(g.io).durationTo(g.deadline).toMilliseconds();
        if (rem_ms <= 0) return error.ReadTimeout;
        const slice_ms: i32 = @intCast(@min(rem_ms, 50));
        var pfds = [_]std.posix.pollfd{.{ .fd = g.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = std.posix.poll(&pfds, slice_ms) catch return error.ReadFailed;
        if (ready > 0) return;
    }
}

pub const HeaderReadError = error{
    EmptyConnection,
    HeaderTooLarge,
    MalformedRequest,
    ReadTimeout,
    ReadFailed,
    OutOfMemory,
};

pub fn readHeaderBlock(
    gpa: std.mem.Allocator,
    guard: ReadGuard,
    reader: *std.Io.Reader,
    buf: *std.ArrayList(u8),
) HeaderReadError!usize {
    while (true) {
        const chunk = try peekHeaderChunk(guard, reader, buf.items.len);
        const take = @min(chunk.len, http.max_header_bytes + 4 - buf.items.len);
        try buf.appendSlice(gpa, chunk[0..take]);
        reader.toss(take);
        if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |sep| return sep;
        if (buf.items.len >= http.max_header_bytes) return error.HeaderTooLarge;
    }
}

fn peekHeaderChunk(guard: ReadGuard, reader: *std.Io.Reader, have: usize) HeaderReadError![]const u8 {
    if (reader.bufferedLen() == 0) try waitReadable(guard);
    return reader.peekGreedy(1) catch |err| switch (err) {
        error.EndOfStream => if (have == 0) error.EmptyConnection else error.MalformedRequest,
        else => error.ReadFailed,
    };
}

pub fn readExactBody(
    gpa: std.mem.Allocator,
    guard: ReadGuard,
    reader: *std.Io.Reader,
    req: *const http.ParsedRequest,
    body_prefix: []const u8,
    max_len: usize,
    require_content_length: bool,
) BodyReadError![]u8 {
    const content_len_u64 = req.content_length orelse {
        if (require_content_length) return error.MissingContentLength;
        return try gpa.alloc(u8, 0);
    };
    if (content_len_u64 > max_len) return error.PayloadTooLarge;
    const content_len: usize = @intCast(content_len_u64);
    const body = try gpa.alloc(u8, content_len);
    errdefer gpa.free(body);

    var filled: usize = @min(body_prefix.len, content_len);
    @memcpy(body[0..filled], body_prefix[0..filled]);
    while (filled < content_len) {
        if (reader.bufferedLen() == 0) try waitReadable(guard);
        const chunk = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedBody,
            else => return error.ReadFailed,
        };
        const take = @min(chunk.len, content_len - filled);
        @memcpy(body[filled .. filled + take], chunk[0..take]);
        reader.toss(take);
        filled += take;
    }
    return body;
}

pub fn writeSseState(w: *std.Io.Writer, state: http.EventState) !void {
    try w.print(
        "data: {{\"refresh_count\":{d},\"audio_seq\":{d},\"paused\":{},\"frontlight_cool\":{d}," ++
            "\"frontlight_warm\":{d},\"fault_count\":{d},\"has_critical_fault\":{},\"sim_time_ns\":{d}," ++
            "\"boot_generation\":{d}}}\n\n",
        .{
            state.refresh_count,
            state.audio_seq,
            state.paused,
            state.frontlight_cool,
            state.frontlight_warm,
            state.fault_count,
            state.has_critical_fault,
            state.sim_time_ns,
            state.boot_generation,
        },
    );
}

pub fn sendRaw(
    io: std.Io,
    stream: std.Io.net.Stream,
    status: u16,
    reason: []const u8,
    extra_hdrs: []const u8,
    content_type: ?[]const u8,
    body: []const u8,
) void {
    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    sw.interface.print(
        "HTTP/1.1 {d} {s}\r\nCache-Control: no-store\r\n{s}",
        .{ status, reason, extra_hdrs },
    ) catch return;
    if (content_type) |ct| sw.interface.print("Content-Type: {s}\r\n", .{ct}) catch return;
    if (status != 304) sw.interface.print("Content-Length: {d}\r\n", .{body.len}) catch return;
    sw.interface.writeAll("Connection: close\r\n\r\n") catch return;
    if (body.len > 0 and status != 304) sw.interface.writeAll(body) catch return;
    sw.interface.flush() catch |err| std.log.debug("web flush failed: {s}", .{@errorName(err)});
}

pub fn sendJson(
    io: std.Io,
    stream: std.Io.net.Stream,
    status: u16,
    reason: []const u8,
    extra_hdrs: []const u8,
    body: []const u8,
) void {
    var hbuf: [256]u8 = undefined;
    const hdrs = std.fmt.bufPrint(&hbuf, "X-Content-Type-Options: nosniff\r\n{s}", .{extra_hdrs}) catch extra_hdrs;
    sendRaw(io, stream, status, reason, hdrs, "application/json", body);
}

pub fn sendJsonResultString(
    gpa: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    field: []const u8,
    val: []const u8,
    bytes_opt: ?u64,
) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const ok = formatResultJson(&out.writer, field, val, bytes_opt);
    if (!ok) {
        sendErr(io, stream, 500, "Internal Server Error", "oom");
        return;
    }
    sendJson(io, stream, 200, "OK", "", out.written());
}

fn formatResultJson(writer: *std.Io.Writer, field: []const u8, val: []const u8, bytes_opt: ?u64) bool {
    writer.print("{{\"ok\":true,\"{s}\":", .{field}) catch return false;
    std.json.Stringify.value(val, .{}, writer) catch return false;
    if (bytes_opt) |n| {
        writer.print(",\"bytes\":{d}}}", .{n}) catch return false;
    } else {
        writer.writeByte('}') catch return false;
    }
    return true;
}

pub fn sendErr(io: std.Io, stream: std.Io.net.Stream, status: u16, reason: []const u8, msg: []const u8) void {
    var buf: [512]u8 = undefined;
    const body = std.fmt.bufPrint(&buf, "{{\"error\":\"{s}\"}}", .{msg}) catch "{\"error\":\"request failed\"}";
    sendJson(io, stream, status, reason, "", body);
}

pub fn sendUnauthorized(io: std.Io, stream: std.Io.net.Stream) void {
    sendJson(
        io,
        stream,
        401,
        "Unauthorized",
        "WWW-Authenticate: Bearer realm=\"ra8-workbench\"\r\n",
        "{\"error\":\"unauthorized\"}",
    );
}

pub fn sendSessionError(io: std.Io, stream: std.Io.net.Stream, err: http.SessionError) void {
    const st: struct { u16, []const u8, []const u8 } = switch (err) {
        error.InvalidArgument => .{ 400, "Bad Request", "invalid argument" },
        error.InvalidElf => .{ 400, "Bad Request", "invalid elf" },
        error.InvalidPath => .{ 400, "Bad Request", "invalid path" },
        error.TooLarge => .{ 413, "Payload Too Large", "payload too large" },
        error.NotReady => .{ 503, "Service Unavailable", "session not ready" },
        error.OutOfMemory => .{ 500, "Internal Server Error", "out of memory" },
        error.InternalError => .{ 500, "Internal Server Error", "internal error" },
    };
    sendErr(io, stream, st[0], st[1], st[2]);
}

pub const ControlArgs = struct { cmd: []const u8, arg: []const u8 };

pub fn extractControlArgs(val: std.json.Value, num_buf: *[64]u8) !ControlArgs {
    if (val != .object) return error.InvalidControl;
    const cmd_val = val.object.get("cmd") orelse return error.InvalidControl;
    if (cmd_val != .string or cmd_val.string.len == 0 or cmd_val.string.len > 128) return error.InvalidControl;
    const arg: []const u8 = if (val.object.get("arg")) |av| switch (av) {
        .string => |s| if (s.len <= 1024) s else return error.InvalidControl,
        .integer => |n| std.fmt.bufPrint(num_buf, "{d}", .{n}) catch return error.InvalidControl,
        .bool => |b| if (b) "true" else "false",
        .null => "",
        else => return error.InvalidControl,
    } else "";
    return .{ .cmd = cmd_val.string, .arg = arg };
}

/// Parse touch JSON bounded dynamically against the active panel's `max_width` x `max_height`.
pub fn parseTouchJson(
    gpa: std.mem.Allocator,
    body: []const u8,
    max_width: u16,
    max_height: u16,
) !http.TouchRequest {
    if (max_width == 0 or max_height == 0) return error.InvalidTouch;
    var parsed = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidTouch;

    const act_val = parsed.value.object.get("action") orelse return error.InvalidTouch;
    if (act_val != .string) return error.InvalidTouch;
    const action = std.meta.stringToEnum(http.TouchAction, act_val.string) orelse return error.InvalidTouch;

    const x_val = parsed.value.object.get("x") orelse return error.InvalidTouch;
    const y_val = parsed.value.object.get("y") orelse return error.InvalidTouch;
    if (x_val != .integer or y_val != .integer) return error.InvalidTouch;
    if (x_val.integer < 0 or x_val.integer >= max_width) return error.InvalidTouch;
    if (y_val.integer < 0 or y_val.integer >= max_height) return error.InvalidTouch;

    var ms: u32 = 80;
    if (parsed.value.object.get("ms")) |ms_val| {
        if (ms_val != .integer or ms_val.integer < 1 or ms_val.integer > 10_000) return error.InvalidTouch;
        ms = @intCast(ms_val.integer);
    }
    return .{ .action = action, .x = @intCast(x_val.integer), .y = @intCast(y_val.integer), .ms = ms };
}

test "writeSseState formats JSON data frame with trailing double newline" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeSseState(&out.writer, .{ .refresh_count = 7, .audio_seq = 12, .paused = true });
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "data: {"));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "}\n\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"refresh_count\":7") != null);
}

test "parseTouchJson validates dynamic panel width and height bounds" {
    const gpa = std.testing.allocator;
    const t1 = try parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":479,\"y\":271,\"ms\":50}", 480, 272);
    try std.testing.expectEqual(@as(u16, 479), t1.x);
    try std.testing.expectEqual(@as(u16, 271), t1.y);
    try std.testing.expectError(
        error.InvalidTouch,
        parseTouchJson(gpa, "{\"action\":\"tap\",\"x\":480,\"y\":0}", 480, 272),
    );
}
