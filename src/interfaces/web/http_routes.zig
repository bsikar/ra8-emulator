//! HTTP/1.1 request dispatch and core API handlers for `ra8.web` (RA8EMU-1607):
//! index + CSP, auth token cookie/Bearer, status, dynamic `X-Frame-*` PNG frames,
//! dynamic-geometry touch, controls, lifecycle actions, and PCM audio polling.
const std = @import("std");

const http = @import("http.zig");
const http_io = @import("http_io.zig");
const http_security = @import("http_security.zig");
const http_stream = @import("http_stream.zig");
const server_mod = @import("server.zig");

pub const max_json_body_bytes: usize = 64 * 1024;
pub const max_audio_samples: usize = 32 * 1024;

pub const ConnCtx = struct {
    server: *server_mod.Server,
    stream: std.Io.net.Stream,
    reader: *std.Io.Reader,
    req: *const http.ParsedRequest,
    body_prefix: []const u8,
    read_deadline: std.Io.Timestamp,
    holds_general_slot: *bool,

    pub fn io(self: *const ConnCtx) std.Io {
        return self.server.io;
    }

    pub fn gpa(self: *const ConnCtx) std.mem.Allocator {
        return self.server.gpa;
    }

    pub fn fail(self: *const ConnCtx, status: u16, reason: []const u8, msg: []const u8) void {
        http_io.sendErr(self.io(), self.stream, status, reason, msg);
    }

    pub fn fail400(self: *const ConnCtx, msg: []const u8) void {
        http_io.sendErr(self.io(), self.stream, 400, "Bad Request", msg);
    }

    pub fn failSession(self: *const ConnCtx, err: http.SessionError) void {
        http_io.sendSessionError(self.io(), self.stream, err);
    }

    pub fn releaseGeneralSlot(self: *ConnCtx) void {
        if (self.holds_general_slot.*) {
            self.holds_general_slot.* = false;
            _ = self.server.active_conns.fetchSub(1, .acq_rel);
        }
    }

    pub fn readBodyOrReply(self: *ConnCtx, max_len: usize, require_cl: bool) ?[]u8 {
        const guard: http_io.ReadGuard = .{
            .io = self.io(),
            .stream = self.stream,
            .stopping = &self.server.stopping,
            .deadline = self.read_deadline,
        };
        return http_io.readExactBody(
            self.gpa(),
            guard,
            self.reader,
            self.req,
            self.body_prefix,
            max_len,
            require_cl,
        ) catch |err| {
            self.replyBodyReadError(err);
            return null;
        };
    }

    fn replyBodyReadError(self: *const ConnCtx, err: http_io.BodyReadError) void {
        if (err == error.ReadTimeout and self.server.stopping.load(.acquire)) return;
        const st: struct { u16, []const u8, []const u8 } = switch (err) {
            error.PayloadTooLarge => .{ 413, "Payload Too Large", "payload too large" },
            error.MissingContentLength => .{ 400, "Bad Request", "missing content-length" },
            error.TruncatedBody => .{ 400, "Bad Request", "truncated request body" },
            error.ReadTimeout => .{ 408, "Request Timeout", "request body timeout" },
            error.OutOfMemory => .{ 500, "Internal Server Error", "out of memory" },
            error.ReadFailed => .{ 400, "Bad Request", "failed reading body" },
        };
        self.fail(st[0], st[1], st[2]);
    }

    pub fn dispatch(self: *ConnCtx) void {
        if (http_security.hasQueryTokenParam(self.req.query)) {
            return self.fail400("token query parameter forbidden; use Authorization header or POST /api/auth/login");
        }
        switch (http_security.validateHost(
            self.req.headerValue("Host"),
            self.server.bound_addr,
            self.server.config.allowed_hosts,
        )) {
            .ok => {},
            .missing => return self.fail400("missing Host header"),
            .forbidden => return self.fail(421, "Misdirected Request", "invalid Host header"),
        }
        const matched = http.matchRoute(self.req.path) orelse return self.fail(404, "Not Found", "not found");
        if (!std.mem.eql(u8, self.req.method, matched.method)) {
            return self.sendMethodNotAllowed(matched.method);
        }
        if (std.mem.eql(u8, self.req.method, "POST") and !http_security.validateCsrf(
            self.req,
            self.server.bound_addr,
            self.server.config.allowed_hosts,
            self.server.config.allowed_origins,
        )) {
            return self.fail(403, "Forbidden", "cross-site request rejected");
        }
        if (matched.route == .auth_login) return self.serveAuthLogin();
        if (!self.checkAuth()) return;
        self.dispatchRoute(matched.route);
    }

    fn sendMethodNotAllowed(self: *const ConnCtx, allowed: []const u8) void {
        var abuf: [32]u8 = undefined;
        const allow_hdr = std.fmt.bufPrint(&abuf, "Allow: {s}\r\n", .{allowed}) catch "";
        http_io.sendJson(
            self.io(),
            self.stream,
            405,
            "Method Not Allowed",
            allow_hdr,
            "{\"error\":\"method not allowed\"}",
        );
    }

    fn checkAuth(self: *ConnCtx) bool {
        const expected = self.server.config.auth_token orelse return true;
        if (!http.isRequestAuthorized(self.req, expected)) {
            http_io.sendUnauthorized(self.io(), self.stream);
            return false;
        }
        return true;
    }

    fn serveAuthLogin(self: *ConnCtx) void {
        if (!http.checkJsonContentType(self.req)) {
            return self.fail(415, "Unsupported Media Type", "expected application/json");
        }
        const body = self.readBodyOrReply(max_json_body_bytes, true) orelse return;
        defer self.gpa().free(body);
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa(), body, .{}) catch {
            return self.fail400("invalid json");
        };
        defer parsed.deinit();
        if (parsed.value != .object) return self.fail400("invalid login payload");
        const tok_val = parsed.value.object.get("token") orelse return self.fail400("missing token");
        if (tok_val != .string) return self.fail400("invalid token");
        const expected = self.server.config.auth_token orelse {
            http_io.sendJson(self.io(), self.stream, 200, "OK", "", "{\"ok\":true}");
            return;
        };
        if (!http.constantTimeEql(tok_val.string, expected)) {
            http_io.sendUnauthorized(self.io(), self.stream);
            return;
        }
        var hbuf: [768]u8 = undefined;
        const extra = std.fmt.bufPrint(
            &hbuf,
            "Set-Cookie: {s}={s}; HttpOnly; SameSite=Strict; Path=/\r\n",
            .{ http.auth_cookie_name, expected },
        ) catch return;
        http_io.sendJson(self.io(), self.stream, 200, "OK", extra, "{\"ok\":true}");
    }

    fn dispatchRoute(self: *ConnCtx, route: http.Route) void {
        switch (route) {
            .index => self.serveIndex(),
            .auth_login => self.serveAuthLogin(),
            .status => self.serveJsonGetter(false),
            .sd_list => self.serveJsonGetter(true),
            .frame => self.serveFrame(),
            .events => http_stream.serveEvents(self),
            .touch => self.serveTouch(),
            .control => self.serveControl(),
            .elf => http_stream.serveElfUpload(self),
            .sd_upload => http_stream.serveSdUpload(self),
            .reboot => self.serveSimpleAction(.reboot),
            .pause => self.serveSimpleAction(.pause),
            .@"resume" => self.serveSimpleAction(.@"resume"),
            .audio => self.serveAudio(),
        }
    }

    fn serveIndex(self: *const ConnCtx) void {
        var hbuf: [512]u8 = undefined;
        const extra = std.fmt.bufPrint(
            &hbuf,
            "Content-Security-Policy: {s}\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n",
            .{http_io.csp_header_value},
        ) catch return;
        http_io.sendRaw(
            self.io(),
            self.stream,
            200,
            "OK",
            extra,
            "text/html; charset=utf-8",
            self.server.config.ui_html,
        );
    }

    fn serveJsonGetter(self: *const ConnCtx, is_sd_list: bool) void {
        const res = if (is_sd_list)
            self.server.session.listSdJson(self.gpa())
        else
            self.server.session.statusJson(self.gpa());
        const body = res catch |err| return self.failSession(err);
        defer self.gpa().free(body);
        http_io.sendJson(self.io(), self.stream, 200, "OK", "", body);
    }

    fn serveFrame(self: *const ConnCtx) void {
        const after_a = http.parseOptionalU64Query(self.gpa(), self.req.query, "after") catch {
            return self.fail400("invalid after parameter");
        };
        const after_gen = after_a orelse (http.parseOptionalU64Query(self.gpa(), self.req.query, "after_gen") catch {
            return self.fail400("invalid after_gen parameter");
        });
        const res = self.server.session.framePng(self.gpa(), after_gen) catch |err| return self.failSession(err);
        defer if (res.png) |p| self.gpa().free(p);
        var hbuf: [384]u8 = undefined;
        const extra = std.fmt.bufPrint(
            &hbuf,
            "X-Frame-Gen: {d}\r\nX-Frame-Width: {d}\r\nX-Frame-Height: {d}\r\nX-Frame-Format: {s}\r\n" ++
                "X-Epd-Refresh: {d}\r\nX-Frontlight-Cool: {d}\r\nX-Frontlight-Warm: {d}\r\n",
            .{
                res.refresh_count,
                res.width,
                res.height,
                res.format,
                res.refresh_count,
                res.frontlight_cool,
                res.frontlight_warm,
            },
        ) catch return;
        if (res.png) |png| {
            http_io.sendRaw(self.io(), self.stream, 200, "OK", extra, "image/png", png);
        } else {
            http_io.sendRaw(self.io(), self.stream, 304, "Not Modified", extra, null, "");
        }
    }

    fn serveTouch(self: *ConnCtx) void {
        if (!http.checkJsonContentType(self.req)) {
            return self.fail(415, "Unsupported Media Type", "expected application/json");
        }
        const body = self.readBodyOrReply(max_json_body_bytes, true) orelse return;
        defer self.gpa().free(body);
        const dims = self.server.session.panelDims();
        const touch_req = http_io.parseTouchJson(self.gpa(), body, dims.width, dims.height) catch {
            return self.fail400("invalid touch payload");
        };
        self.server.session.touch(touch_req) catch |err| return self.failSession(err);
        http_io.sendJson(self.io(), self.stream, 200, "OK", "", "{\"ok\":true}");
    }

    fn serveControl(self: *ConnCtx) void {
        if (!http.checkJsonContentType(self.req)) {
            return self.fail(415, "Unsupported Media Type", "expected application/json");
        }
        const body = self.readBodyOrReply(max_json_body_bytes, true) orelse return;
        defer self.gpa().free(body);
        var parsed = std.json.parseFromSlice(std.json.Value, self.gpa(), body, .{}) catch {
            return self.fail400("invalid json");
        };
        defer parsed.deinit();

        var arg_fmt_buf: [64]u8 = undefined;
        const ctl = http_io.extractControlArgs(parsed.value, &arg_fmt_buf) catch {
            return self.fail400("invalid control payload");
        };
        var out_buf: [2048]u8 = undefined;
        const result_text = self.server.session.control(ctl.cmd, ctl.arg, &out_buf) catch |err| {
            return self.failSession(err);
        };
        http_io.sendJsonResultString(self.gpa(), self.io(), self.stream, "result", result_text, null);
    }

    const SimpleAction = enum { reboot, pause, @"resume" };

    fn serveSimpleAction(self: *ConnCtx, action: SimpleAction) void {
        if (!http.checkJsonContentType(self.req)) {
            return self.fail(415, "Unsupported Media Type", "expected application/json");
        }
        const body = self.readBodyOrReply(max_json_body_bytes, false) orelse return;
        defer self.gpa().free(body);
        const res = switch (action) {
            .reboot => self.server.session.reboot(),
            .pause => self.server.session.setPaused(true),
            .@"resume" => self.server.session.setPaused(false),
        };
        res catch |err| return self.failSession(err);
        http_io.sendJson(self.io(), self.stream, 200, "OK", "", switch (action) {
            .reboot => "{\"ok\":true}",
            .pause => "{\"ok\":true,\"paused\":true}",
            .@"resume" => "{\"ok\":true,\"paused\":false}",
        });
    }

    fn serveAudio(self: *const ConnCtx) void {
        const since_seq = (http.parseOptionalU64Query(self.gpa(), self.req.query, "since") catch {
            return self.fail400("invalid since parameter");
        }) orelse 0;
        const pcm = self.gpa().alloc(i16, max_audio_samples) catch {
            return self.fail(500, "Internal Server Error", "oom");
        };
        defer self.gpa().free(pcm);

        const chunk = self.server.session.readAudio(since_seq, pcm) catch |err| return self.failSession(err);
        const count = @min(chunk.sample_count, pcm.len);
        const raw = self.gpa().alloc(u8, count * 2) catch {
            return self.fail(500, "Internal Server Error", "oom");
        };
        defer self.gpa().free(raw);
        for (pcm[0..count], 0..) |sample, idx| {
            std.mem.writeInt(i16, raw[idx * 2 ..][0..2], sample, .little);
        }

        var hbuf: [128]u8 = undefined;
        const extra = std.fmt.bufPrint(
            &hbuf,
            "X-Audio-Seq: {d}\r\nX-Audio-Rate: {d}\r\n",
            .{ chunk.next_seq, chunk.sample_rate_hz },
        ) catch return;
        http_io.sendRaw(self.io(), self.stream, 200, "OK", extra, "application/octet-stream", raw);
    }
};

test "http_routes constants are bounded" {
    try std.testing.expectEqual(@as(usize, 64 * 1024), max_json_body_bytes);
    try std.testing.expectEqual(@as(usize, 32 * 1024), max_audio_samples);
}
