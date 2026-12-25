//! Bounded HTTP/HTTPS and mTLS transport for bench custodian API calls.
const std = @import("std");

const config = @import("config.zig");
const protocol = @import("protocol.zig");

pub const max_response_bytes: usize = 256 * 1024;

pub const Method = enum {
    get,
    post,

    fn toHttp(self: Method) std.http.Method {
        return switch (self) {
            .get => .GET,
            .post => .POST,
        };
    }

    fn asText(self: Method) []const u8 {
        return switch (self) {
            .get => "GET",
            .post => "POST",
        };
    }
};

pub const Response = struct {
    status: u16,
    body: []u8,

    pub fn deinit(self: *Response, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.body = &.{};
    }
};

pub fn send(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    method: Method,
    path: []const u8,
    body_json: ?[]const u8,
) !Response {
    if (cfg.usesMtls()) {
        return sendMtlsCurl(allocator, io, cfg, method, path, body_json);
    }
    return sendHttpWithTimeout(allocator, io, cfg, method, path, body_json);
}

fn sendHttpWithTimeout(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    method: Method,
    path: []const u8,
    body_json: ?[]const u8,
) !Response {
    const Outcome = union(enum) {
        done: anyerror!Response,
        timeout: std.Io.Cancelable!void,
    };
    var results: [2]Outcome = undefined;
    var select = std.Io.Select(Outcome).init(io, &results);
    defer drainCanceledHttpSelect(allocator, &select);
    select.concurrent(.done, sendHttp, .{ allocator, io, cfg, method, path, body_json }) catch {
        return error.CustodianUnavailable;
    };
    const timeout = std.Io.Duration.fromMilliseconds(@intCast(cfg.timeout_ms));
    select.concurrent(.timeout, std.Io.sleep, .{ io, timeout, .awake }) catch {
        return error.CustodianUnavailable;
    };
    const finished = select.await() catch return error.CustodianUnavailable;
    return switch (finished) {
        .done => |res| res catch return error.CustodianUnavailable,
        .timeout => error.CustodianUnavailable,
    };
}

fn drainCanceledHttpSelect(allocator: std.mem.Allocator, select: anytype) void {
    while (select.cancel()) |rem| {
        if (rem != .done) continue;
        var resp = rem.done catch |err| {
            std.log.debug("custodian: canceled request ended with {s}", .{@errorName(err)});
            continue;
        };
        resp.deinit(allocator);
    }
}

fn sendHttp(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    method: Method,
    path: []const u8,
    body_json: ?[]const u8,
) !Response {
    const full_url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ cfg.baseUrl(), path });
    defer allocator.free(full_url);
    const uri = std.Uri.parse(full_url) catch return error.CustodianUnavailable;

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    if (cfg.ca_file) |ca_path| {
        try loadCustomCa(&client, allocator, io, ca_path);
    }

    const auth_header = if (cfg.token) |tok|
        try std.fmt.allocPrint(allocator, "Bearer {s}", .{tok})
    else
        null;
    defer if (auth_header) |hdr| allocator.free(hdr);

    var req = client.request(method.toHttp(), uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .content_type = if (body_json != null) .{ .override = "application/json" } else .omit,
            .authorization = if (auth_header) |hdr| .{ .override = hdr } else .default,
        },
        .extra_headers = &.{.{ .name = "Accept", .value = "application/json" }},
    }) catch return error.CustodianUnavailable;
    defer req.deinit();

    sendRequestBody(&req, body_json) catch return error.CustodianUnavailable;
    var response = req.receiveHead(&.{}) catch return error.CustodianUnavailable;
    const body = try readBoundedHttpBody(allocator, &response);
    return .{
        .status = @backingInt(response.head.status),
        .body = body,
    };
}

fn loadCustomCa(
    client: *std.http.Client,
    allocator: std.mem.Allocator,
    io: std.Io,
    ca_path: []const u8,
) !void {
    const now = std.Io.Clock.real.now(io);
    var bundle: std.crypto.Certificate.Bundle = .empty;
    errdefer bundle.deinit(allocator);
    if (std.fs.path.isAbsolute(ca_path)) {
        bundle.addCertsFromFilePathAbsolute(allocator, io, now, ca_path) catch {
            return error.CustodianUnavailable;
        };
    } else {
        bundle.addCertsFromFilePath(allocator, io, now, std.Io.Dir.cwd(), ca_path) catch {
            return error.CustodianUnavailable;
        };
    }
    client.now = now;
    client.ca_bundle = bundle;
}

fn sendRequestBody(req: *std.http.Client.Request, body_json: ?[]const u8) !void {
    if (body_json) |payload| {
        req.transfer_encoding = .{ .content_length = payload.len };
        var body = try req.sendBodyUnflushed(&.{});
        try body.writer.writeAll(payload);
        try body.end();
        try req.connection.?.flush();
        return;
    }
    try req.sendBodiless();
}

fn readBoundedHttpBody(allocator: std.mem.Allocator, response: *std.http.Client.Response) ![]u8 {
    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.CustodianUnavailable,
    };
    defer if (decompress_buffer.len != 0) allocator.free(decompress_buffer);

    var transfer_buffer: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const count = reader.readSliceShort(&chunk) catch return error.CustodianUnavailable;
        if (count == 0) break;
        if (count > max_response_bytes - out.items.len) return error.CustodianUnavailable;
        try out.appendSlice(allocator, chunk[0..count]);
    }
    return out.toOwnedSlice(allocator);
}

fn sendMtlsCurl(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    method: Method,
    path: []const u8,
    body_json: ?[]const u8,
) !Response {
    const full_url = try std.fmt.allocPrint(allocator, "{s}{s}", .{ cfg.baseUrl(), path });
    defer allocator.free(full_url);
    const max_secs: u32 = @max(1, (cfg.timeout_ms +| 999) / 1000);
    var timeout_buf: [16]u8 = undefined;
    const timeout_str = std.fmt.bufPrint(&timeout_buf, "{d}", .{max_secs}) catch
        return error.CustodianUnavailable;

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{
        "curl",       "--silent",                 "--show-error", "--tlsv1.3",
        "--max-time", timeout_str,                "--request",    method.asText(),
        "--cert",     cfg.cert_file.?,            "--key",        cfg.key_file.?,
        "--header",   "Accept: application/json", "--write-out",  "\n%{http_code}",
    });
    if (cfg.ca_file) |ca| {
        try argv.appendSlice(allocator, &.{ "--cacert", ca });
    }
    const auth_header = if (cfg.token) |tok|
        try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{tok})
    else
        null;
    defer if (auth_header) |hdr| allocator.free(hdr);
    if (auth_header) |hdr| {
        try argv.appendSlice(allocator, &.{ "--header", hdr });
    }
    if (body_json != null) {
        try argv.appendSlice(allocator, &.{
            "--header",      "Content-Type: application/json",
            "--data-binary", "@-",
        });
    }
    try argv.appendSlice(allocator, &.{ "--", full_url });

    const raw = try runSubprocessBounded(
        allocator,
        io,
        argv.items,
        body_json orelse "",
        max_response_bytes + 32,
    );
    defer allocator.free(raw);
    return splitCurlOutput(allocator, raw);
}

fn splitCurlOutput(allocator: std.mem.Allocator, raw: []const u8) !Response {
    const sep = std.mem.lastIndexOfScalar(u8, raw, '\n') orelse return error.CustodianUnavailable;
    const code_text = std.mem.trim(u8, raw[sep + 1 ..], " \r\n");
    const status = std.fmt.parseInt(u16, code_text, 10) catch return error.CustodianUnavailable;
    if (status < 100 or status > 599) return error.CustodianUnavailable;
    const body = try allocator.dupe(u8, raw[0..sep]);
    return .{ .status = status, .body = body };
}

pub fn runNeutralHelper(
    allocator: std.mem.Allocator,
    io: std.Io,
    helper_path: []const u8,
    challenge_json: []const u8,
) ![]u8 {
    const raw = try runSubprocessBounded(
        allocator,
        io,
        &.{helper_path},
        challenge_json,
        protocol.max_receipt_bytes + 64,
    );
    defer allocator.free(raw);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > protocol.max_receipt_bytes) {
        return error.CustodianUnavailable;
    }
    return allocator.dupe(u8, trimmed);
}

fn runSubprocessBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    stdin_bytes: []const u8,
    max_stdout: usize,
) ![]u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return error.CustodianUnavailable;
    var reaped = false;
    errdefer if (!reaped) {
        if (child.stdin) |in_file| in_file.close(io);
        child.stdin = null;
        child.kill(io);
    };
    if (child.stdin) |in_file| {
        if (stdin_bytes.len != 0) {
            in_file.writeStreamingAll(io, stdin_bytes) catch return error.CustodianUnavailable;
        }
        in_file.close(io);
        child.stdin = null;
    }
    const stdout_file = child.stdout orelse return error.CustodianUnavailable;
    const output = try readPipeBounded(allocator, io, stdout_file, max_stdout);
    errdefer allocator.free(output);
    const term = child.wait(io) catch return error.CustodianUnavailable;
    reaped = true;
    switch (term) {
        .exited => |code| if (code != 0) return error.CustodianUnavailable,
        else => return error.CustodianUnavailable,
    }
    return output;
}

fn readPipeBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    max_bytes: usize,
) ![]u8 {
    var reader_buf: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &reader_buf);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const count = reader.interface.readSliceShort(&chunk) catch return error.CustodianUnavailable;
        if (count == 0) break;
        if (count > max_bytes - out.items.len) return error.CustodianUnavailable;
        try out.appendSlice(allocator, chunk[0..count]);
    }
    return out.toOwnedSlice(allocator);
}
