//! Streaming HTTP/1.1 handlers for `ra8.web`: SSE event loop with fast
//! peer-disconnect detection and throttled `sim_time_ns`, ELF upload, and
//! 64 KiB streaming FAT32 microSD uploads (RA8EMU-1607, RA8EMU-1742, RA8EMU-1752).
const std = @import("std");

const http = @import("http.zig");
const http_io = @import("http_io.zig");
const routes = @import("http_routes.zig");
const server_mod = @import("server.zig");

pub const max_elf_bytes: usize = 16 * 1024 * 1024;
pub const elf_magic = "\x7fELF";
const time_push_interval_ms: i64 = 1_000;

pub fn serveEvents(ctx: *routes.ConnCtx) void {
    const sse_limit = if (ctx.server.config.max_sse_conns == 0) 8 else ctx.server.config.max_sse_conns;
    if (ctx.server.active_sse_conns.fetchAdd(1, .acq_rel) >= sse_limit) {
        _ = ctx.server.active_sse_conns.fetchSub(1, .acq_rel);
        http_io.sendJson(
            ctx.io(),
            ctx.stream,
            503,
            "Service Unavailable",
            "",
            "{\"error\":\"too many event streams\"}",
        );
        return;
    }
    defer _ = ctx.server.active_sse_conns.fetchSub(1, .acq_rel);
    ctx.releaseGeneralSlot();
    runSseLoop(ctx);
}

fn runSseLoop(ctx: *const routes.ConnCtx) void {
    var wbuf: [2048]u8 = undefined;
    var sw = ctx.stream.writer(ctx.io(), &wbuf);
    sw.interface.writeAll(
        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n" ++
            "Connection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\n",
    ) catch return;
    var last = ctx.server.session.eventState();
    http_io.writeSseState(&sw.interface, last) catch return;
    sw.interface.flush() catch return;

    const poll_ms = @max(@as(u32, 5), @min(ctx.server.config.sse_poll_ms, 1000));
    const keepalive_ms = @max(@as(u32, 20), ctx.server.config.sse_keepalive_ms);
    var last_tx = std.Io.Clock.awake.now(ctx.io());

    while (!ctx.server.stopping.load(.acquire)) {
        ctx.server.sleepMs(poll_ms);
        if (ctx.server.stopping.load(.acquire)) break;
        if (http_io.isSocketClosed(ctx.stream)) break;
        if (!tickSse(ctx, &sw.interface, &last, &last_tx, keepalive_ms)) break;
    }
}

fn tickSse(
    ctx: *const routes.ConnCtx,
    writer: *std.Io.Writer,
    last: *http.EventState,
    last_tx: *std.Io.Timestamp,
    keepalive_ms: u32,
) bool {
    const cur = ctx.server.session.eventState();
    const now = std.Io.Clock.awake.now(ctx.io());
    const elapsed_ms = last_tx.durationTo(now).toMilliseconds();
    const visible_changed = !cur.eqlPush(last.*);
    const time_heartbeat = cur.sim_time_ns != last.sim_time_ns and elapsed_ms >= time_push_interval_ms;

    if (visible_changed or time_heartbeat) {
        last.* = cur;
        http_io.writeSseState(writer, cur) catch return false;
        writer.flush() catch return false;
        last_tx.* = now;
        return true;
    }
    if (elapsed_ms >= @as(i64, keepalive_ms)) {
        writer.writeAll(": keepalive\n\n") catch return false;
        writer.flush() catch return false;
        last_tx.* = now;
    }
    return true;
}

pub fn serveElfUpload(ctx: *routes.ConnCtx) void {
    if (!http.checkBinaryContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected raw binary body");
    }
    const slot = http.parseElfSlotQuery(ctx.gpa(), ctx.req.query) catch {
        return ctx.fail400("invalid slot parameter");
    };
    const reboot_now = http.parseBoolQuery(ctx.gpa(), ctx.req.query, "reboot", true) catch {
        return ctx.fail400("invalid reboot parameter");
    };
    const name_opt = http.parseQueryParam(ctx.gpa(), ctx.req.query, "name") catch {
        return ctx.fail400("invalid name encoding");
    };
    defer if (name_opt) |n| ctx.gpa().free(n);
    const name = name_opt orelse if (slot == .cpu0) "cpu0.elf" else "cpu1.elf";
    if (!http.isSafeFileName(name)) return ctx.fail400("invalid elf name");

    const body = ctx.readBodyOrReply(max_elf_bytes, true) orelse return;
    defer ctx.gpa().free(body);
    if (body.len < elf_magic.len or !std.mem.eql(u8, body[0..elf_magic.len], elf_magic)) {
        return ctx.fail400("invalid ELF magic");
    }
    ctx.server.session.loadElf(slot, name, body, reboot_now) catch |err| return ctx.failSession(err);

    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(
        &buf,
        "{{\"ok\":true,\"slot\":\"{s}\",\"bytes\":{d},\"rebooted\":{}}}",
        .{ slot.label(), body.len, reboot_now },
    ) catch "{\"ok\":true}";
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", msg);
}

const BodyStream = struct {
    conn: *routes.ConnCtx,
    prefix_off: usize = 0,
    remaining: u64,
    timeout_ms: u32,
    last_err: ?http.StreamReadError = null,

    fn readChunk(raw: *anyopaque, dst: []u8) http.StreamReadError!usize {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.remaining == 0 or dst.len == 0) return 0;
        const want: usize = @intCast(@min(@as(u64, dst.len), self.remaining));
        if (self.prefix_off < self.conn.body_prefix.len) {
            const take = @min(self.conn.body_prefix.len - self.prefix_off, want);
            @memcpy(dst[0..take], self.conn.body_prefix[self.prefix_off .. self.prefix_off + take]);
            self.prefix_off += take;
            self.remaining -= take;
            return take;
        }
        return self.readFromSocket(dst[0..want]);
    }

    fn readFromSocket(self: *@This(), dst: []u8) http.StreamReadError!usize {
        if (self.conn.reader.bufferedLen() == 0) {
            const now = std.Io.Clock.awake.now(self.conn.io());
            const deadline = now.addDuration(.fromMilliseconds(@as(i64, self.timeout_ms)));
            http_io.waitReadable(.{
                .io = self.conn.io(),
                .stream = self.conn.stream,
                .stopping = &self.conn.server.stopping,
                .deadline = deadline,
            }) catch |err| {
                const se: http.StreamReadError = if (err == error.ReadTimeout) error.ReadTimeout else error.ReadFailed;
                self.last_err = se;
                return se;
            };
        }
        const chunk = self.conn.reader.peekGreedy(1) catch |err| {
            const se: http.StreamReadError = if (err == error.EndOfStream) error.TruncatedBody else error.ReadFailed;
            self.last_err = se;
            return se;
        };
        const take = @min(chunk.len, dst.len);
        @memcpy(dst[0..take], chunk[0..take]);
        self.conn.reader.toss(take);
        self.remaining -= take;
        return take;
    }
};

pub fn serveSdUpload(ctx: *routes.ConnCtx) void {
    if (!http.checkBinaryContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected raw binary body");
    }
    const rel_path = (http.parseQueryParam(ctx.gpa(), ctx.req.query, "path") catch {
        return ctx.fail400("invalid path encoding");
    }) orelse return ctx.fail400("missing path parameter");
    defer ctx.gpa().free(rel_path);
    if (!http.validateSdRelPath(rel_path)) return ctx.fail400("invalid sd path");

    const content_len = ctx.req.content_length orelse return ctx.fail400("missing content-length");
    const limit = ctx.server.session.maxSdBytes() orelse ctx.server.config.max_sd_bytes;
    if (content_len > limit) return ctx.fail(413, "Payload Too Large", "payload too large");

    if (ctx.server.session.vtable.uploadSdStream) |stream_fn| {
        return serveSdUploadStream(ctx, stream_fn, rel_path, content_len);
    }
    const body = ctx.readBodyOrReply(@intCast(@min(limit, std.math.maxInt(usize))), true) orelse return;
    defer ctx.gpa().free(body);
    ctx.server.session.uploadSd(rel_path, body) catch |err| return ctx.failSession(err);
    http_io.sendJsonResultString(ctx.gpa(), ctx.io(), ctx.stream, "path", rel_path, body.len);
}

fn serveSdUploadStream(
    ctx: *routes.ConnCtx,
    stream_fn: server_mod.UploadSdStreamFn,
    rel_path: []const u8,
    content_len: u64,
) void {
    var bs: BodyStream = .{
        .conn = ctx,
        .remaining = content_len,
        .timeout_ms = if (ctx.server.config.read_timeout_ms == 0) 15_000 else ctx.server.config.read_timeout_ms,
    };
    stream_fn(ctx.server.session.ctx, rel_path, content_len, &bs, BodyStream.readChunk) catch |err| {
        if (bs.last_err) |se| return replyStreamErr(ctx, se);
        return ctx.failSession(err);
    };
    if (bs.remaining != 0) return ctx.fail400("truncated request body");
    http_io.sendJsonResultString(ctx.gpa(), ctx.io(), ctx.stream, "path", rel_path, content_len);
}

fn replyStreamErr(ctx: *const routes.ConnCtx, se: http.StreamReadError) void {
    if (se == error.ReadTimeout and ctx.server.stopping.load(.acquire)) return;
    switch (se) {
        error.ReadTimeout => ctx.fail(408, "Request Timeout", "request body timeout"),
        error.TruncatedBody => ctx.fail400("truncated request body"),
        error.ReadFailed => ctx.fail400("failed reading body"),
    }
}

test "http_stream constants match ELF magic" {
    try std.testing.expectEqualStrings("\x7fELF", elf_magic);
}
