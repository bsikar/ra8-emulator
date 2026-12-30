//! Real loopback TCP end-to-end tests for Mode 3 Hosted Streamable HTTP
//! (`ra8_emulator serve --mcp-http`, `RA8EMU-1509`).
const mcp = @import("mcp");
const ra8_mcp = @import("ra8_mcp");
const std = @import("std");

const Ed25519 = std.crypto.sign.Ed25519;
const b64url = std.base64.url_safe_no_pad;

const HttpResponse = struct {
    status: u16,
    headers: []u8,
    body: []u8,

    fn deinit(self: *HttpResponse, gpa: std.mem.Allocator) void {
        gpa.free(self.headers);
        gpa.free(self.body);
    }

    fn headerValue(self: *const HttpResponse, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, self.headers, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " \t");
            }
        }
        return null;
    }
};

fn rawRequest(
    gpa: std.mem.Allocator,
    io: std.Io,
    port: u16,
    raw_req: []const u8,
) !HttpResponse {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(raw_req);
    try sw.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var resp_bytes: std.ArrayList(u8) = .empty;
    defer resp_bytes.deinit(gpa);
    while (true) {
        const chunk = sr.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try resp_bytes.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
    }

    const sep = std.mem.indexOf(u8, resp_bytes.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const hdrs = resp_bytes.items[0..sep];
    const body = resp_bytes.items[sep + 4 ..];
    const sp1 = std.mem.indexOfScalar(u8, hdrs, ' ') orelse return error.InvalidHttpResponse;
    const status = try std.fmt.parseInt(u16, hdrs[sp1 + 1 .. sp1 + 4], 10);
    return .{
        .status = status,
        .headers = try gpa.dupe(u8, hdrs),
        .body = try gpa.dupe(u8, body),
    };
}

fn signEd25519Jwt(
    gpa: std.mem.Allocator,
    kp: Ed25519.KeyPair,
    kid: []const u8,
    payload_json: []const u8,
) ![]u8 {
    const hdr_json = try std.fmt.allocPrint(gpa, "{{\"alg\":\"EdDSA\",\"typ\":\"JWT\",\"kid\":\"{s}\"}}", .{kid});
    defer gpa.free(hdr_json);
    const h_len = b64url.Encoder.calcSize(hdr_json.len);
    const p_len = b64url.Encoder.calcSize(payload_json.len);
    const h_buf = try gpa.alloc(u8, h_len);
    defer gpa.free(h_buf);
    const p_buf = try gpa.alloc(u8, p_len);
    defer gpa.free(p_buf);
    const h_b64 = b64url.Encoder.encode(h_buf, hdr_json);
    const p_b64 = b64url.Encoder.encode(p_buf, payload_json);
    const signing_input = try std.fmt.allocPrint(gpa, "{s}.{s}", .{ h_b64, p_b64 });
    defer gpa.free(signing_input);
    const sig = try kp.sign(signing_input, null);
    var s_buf: [128]u8 = undefined;
    const s_b64 = b64url.Encoder.encode(&s_buf, &sig.toBytes());
    return try std.fmt.allocPrint(gpa, "{s}.{s}", .{ signing_input, s_b64 });
}

fn writeTempJwks(gpa: std.mem.Allocator, io: std.Io, kp: Ed25519.KeyPair) ![]u8 {
    var x_buf: [64]u8 = undefined;
    const x_b64 = b64url.Encoder.encode(&x_buf, &kp.public_key.bytes);
    const jwks_json = try std.fmt.allocPrint(
        gpa,
        "{{\"keys\":[{{\"kty\":\"OKP\",\"crv\":\"Ed25519\",\"use\":\"sig\",\"alg\":\"EdDSA\",\"kid\":\"k-e2e\",\"x\":\"{s}\"}}]}}",
        .{x_b64},
    );
    defer gpa.free(jwks_json);

    var rand: [8]u8 = undefined;
    try io.randomSecure(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/mcp-e2e-jwks-{s}.json", .{hex});
    errdefer gpa.free(path);
    try std.Io.Dir.cwd().createDirPath(io, ".zig-cache");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = jwks_json });
    return path;
}

fn serveThread(srv: *ra8_mcp.http_server.HttpServer) void {
    srv.serve() catch |err| std.log.debug("http_e2e: server exit: {s}", .{@errorName(err)});
}

fn expectSecurityRejects(gpa: std.mem.Allocator, io: std.Io, port: u16, expired_jwt: []const u8) !void {
    // 1. Unauthenticated RFC 9728 well-known metadata.
    const wk_req = try std.fmt.allocPrint(
        gpa,
        "GET /.well-known/oauth-protected-resource HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\n\r\n",
        .{port},
    );
    defer gpa.free(wk_req);
    var wk = try rawRequest(gpa, io, port, wk_req);
    defer wk.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), wk.status);
    try std.testing.expect(std.mem.indexOf(u8, wk.body, "\"resource\":\"https://mcp.example.com/mcp\"") != null);

    // 2. Missing Bearer -> 401 + WWW-Authenticate resource_metadata.
    const noauth_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
        .{port},
    );
    defer gpa.free(noauth_req);
    var noauth = try rawRequest(gpa, io, port, noauth_req);
    defer noauth.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 401), noauth.status);
    const www = noauth.headerValue("www-authenticate") orelse return error.MissingWwwAuthenticate;
    try std.testing.expect(std.mem.indexOf(u8, www, "resource_metadata=\"https://mcp.example.com/.well-known/oauth-protected-resource\"") != null);

    // 3. Expired JWT -> 401.
    const exp_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{{}}",
        .{ port, expired_jwt },
    );
    defer gpa.free(exp_req);
    var exp_resp = try rawRequest(gpa, io, port, exp_req);
    defer exp_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 401), exp_resp.status);

    // 4. Query ?token= -> 400.
    const qtok_req = try std.fmt.allocPrint(
        gpa,
        "GET /mcp?token=secret HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n",
        .{port},
    );
    defer gpa.free(qtok_req);
    var qtok = try rawRequest(gpa, io, port, qtok_req);
    defer qtok.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 400), qtok.status);

    // 5. Origin: null -> 403, wrong Host -> 421.
    const orig_req = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: null\r\nContent-Length: 0\r\n\r\n",
        .{port},
    );
    defer gpa.free(orig_req);
    var orig = try rawRequest(gpa, io, port, orig_req);
    defer orig.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 403), orig.status);

    var bad_host = try rawRequest(gpa, io, port, "POST /mcp HTTP/1.1\r\nHost: evil.example\r\nContent-Length: 0\r\n\r\n");
    defer bad_host.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 421), bad_host.status);
}

fn postMcp(
    gpa: std.mem.Allocator,
    io: std.Io,
    port: u16,
    jwt: []const u8,
    sid: ?[]const u8,
    body: []const u8,
) !HttpResponse {
    const req = if (sid) |s|
        try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, jwt, s, body.len, body },
        )
    else
        try std.fmt.allocPrint(
            gpa,
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ port, jwt, body.len, body },
        );
    defer gpa.free(req);
    return try rawRequest(gpa, io, port, req);
}

fn verifySseKeepaliveAndReplay(
    gpa: std.mem.Allocator,
    io: std.Io,
    srv: *ra8_mcp.http_server.HttpServer,
    port: u16,
    jwt: []const u8,
    sid: []const u8,
) !void {
    // Push two events into the session ring; connect with Last-Event-ID: 1 to verify replay of #2 + keepalive.
    const lookup = srv.pool.findAndRetain(sid, "analyst-1");
    const sess = switch (lookup) {
        .ok => |s| s,
        else => return error.SessionNotFound,
    };
    defer sess.release(gpa);
    _ = try sess.pushEvent(gpa, io, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/test\",\"params\":{\"n\":1}}");
    _ = try sess.pushEvent(gpa, io, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/test\",\"params\":{\"n\":2}}");

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const sse_req = try std.fmt.allocPrint(
        gpa,
        "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\nAccept: text/event-stream\r\nLast-Event-ID: 1\r\n\r\n",
        .{ port, jwt, sid },
    );
    defer gpa.free(sse_req);

    var wbuf: [1024]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(sse_req);
    try sw.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(gpa);
    while (std.mem.indexOf(u8, acc.items, ": keepalive\n\n") == null) {
        const chunk = try sr.interface.peekGreedy(1);
        try acc.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
        if (acc.items.len > 64 * 1024) return error.KeepaliveNotSeen;
    }

    try std.testing.expect(std.mem.indexOf(u8, acc.items, "text/event-stream") != null);
    try std.testing.expect(std.mem.indexOf(u8, acc.items, "no-cache") != null);
    try std.testing.expect(std.mem.indexOf(u8, acc.items, "x-accel-buffering: no") != null or
        std.mem.indexOf(u8, acc.items, "X-Accel-Buffering: no") != null);
    try std.testing.expect(std.mem.indexOf(u8, acc.items, "id: 2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, acc.items, "id: 1\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, acc.items, ": keepalive\n\n") != null);
}

test "Mode 3 Streamable HTTP E2E: JWKS auth, RFC 9728, tools, SSE keepalive/replay, DELETE" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x5A));
    const jwks_path = try writeTempJwks(gpa, io, kp);
    defer {
        std.Io.Dir.cwd().deleteFile(io, jwks_path) catch |err| {
            std.log.debug("http_e2e: cleanup jwks failed: {s}", .{@errorName(err)});
        };
        gpa.free(jwks_path);
    }

    const now = ra8_mcp.http_auth.currentEpochSec(io);
    const valid_pay = try std.fmt.allocPrint(
        gpa,
        "{{\"iss\":\"https://auth.example.com/\",\"aud\":\"https://mcp.example.com/mcp\",\"sub\":\"analyst-1\",\"scope\":\"ra8:mcp:analyst\",\"exp\":{d}}}",
        .{now + 3600},
    );
    defer gpa.free(valid_pay);
    const valid_jwt = try signEd25519Jwt(gpa, kp, "k-e2e", valid_pay);
    defer gpa.free(valid_jwt);

    const expired_pay = try std.fmt.allocPrint(
        gpa,
        "{{\"iss\":\"https://auth.example.com/\",\"aud\":\"https://mcp.example.com/mcp\",\"sub\":\"analyst-1\",\"scope\":\"ra8:mcp:analyst\",\"exp\":{d}}}",
        .{now - 3600},
    );
    defer gpa.free(expired_pay);
    const expired_jwt = try signEd25519Jwt(gpa, kp, "k-e2e", expired_pay);
    defer gpa.free(expired_jwt);

    const srv = try ra8_mcp.http_server.HttpServer.init(gpa, io, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .public_url = "https://mcp.example.com/mcp",
        .sse_keepalive_ms = 50,
        .auth = .{
            .jwks_file = jwks_path,
            .issuer = "https://auth.example.com/",
            .audience = "https://mcp.example.com/mcp",
            .public_url = "https://mcp.example.com/mcp",
        },
        .pool = .{ .max_sessions = 4, .session_ttl_ms = 60_000, .rate_limit_per_min = 120 },
    });
    defer srv.deinit();

    const port = srv.boundPort();
    const th = try std.Thread.spawn(.{}, serveThread, .{srv});
    defer {
        srv.stop();
        th.join();
    }

    try expectSecurityRejects(gpa, io, port, expired_jwt);

    // 6. Initialize -> receives Mcp-Session-Id.
    const init_body =
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"e2e\",\"version\":\"1\"}}}";
    var init_resp = try postMcp(gpa, io, port, valid_jwt, null, init_body);
    defer init_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), init_resp.status);
    const sid = try gpa.dupe(u8, init_resp.headerValue("mcp-session-id") orelse return error.MissingSessionId);
    defer gpa.free(sid);
    try std.testing.expectEqual(@as(usize, 64), sid.len);

    // 7. notifications/initialized -> 202.
    var notif = try postMcp(gpa, io, port, valid_jwt, sid, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}");
    defer notif.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 202), notif.status);

    // 8. tools/list -> 200 with curated catalog.
    var list = try postMcp(gpa, io, port, valid_jwt, sid, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}");
    defer list.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), list.status);
    try std.testing.expect(std.mem.indexOf(u8, list.body, "\"ra8_session_info\"") != null);

    // 9. tools/call ra8_session_info -> allowed under ra8:mcp:analyst.
    const call_status =
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"ra8_session_info\",\"arguments\":{}}}";
    var st_resp = try postMcp(gpa, io, port, valid_jwt, sid, call_status);
    defer st_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), st_resp.status);
    try std.testing.expect(std.mem.indexOf(u8, st_resp.body, "\"isError\":true") == null);

    // 10. tools/call ra8_reset_image -> blocked by GuardState under ra8:mcp:analyst.
    const call_reset =
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"ra8_reset_image\",\"arguments\":{}}}";
    var rst_resp = try postMcp(gpa, io, port, valid_jwt, sid, call_reset);
    defer rst_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), rst_resp.status);
    try std.testing.expect(
        std.mem.indexOf(u8, rst_resp.body, "\"error\"") != null or
            std.mem.indexOf(u8, rst_resp.body, "\"isError\":true") != null,
    );

    // 11. SSE stream with Cloudflare headers, Last-Event-ID replay, and : keepalive\n\n ping.
    try verifySseKeepaliveAndReplay(gpa, io, srv, port, valid_jwt, sid);

    // 12. DELETE /mcp -> 204 and subsequent call -> 404.
    const del_req = try std.fmt.allocPrint(
        gpa,
        "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nMcp-Session-Id: {s}\r\n\r\n",
        .{ port, valid_jwt, sid },
    );
    defer gpa.free(del_req);
    var del_resp = try rawRequest(gpa, io, port, del_req);
    defer del_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 204), del_resp.status);

    var after_del = try postMcp(gpa, io, port, valid_jwt, sid, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/list\",\"params\":{}}");
    defer after_del.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 404), after_del.status);
}

fn expectContinuePost(gpa: std.mem.Allocator, io: std.Io, port: u16, jwt: []const u8, body: []const u8) ![]u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const head = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nExpect: 100-continue\r\nContent-Length: {d}\r\n\r\n",
        .{ port, jwt, body.len },
    );
    defer gpa.free(head);

    var wbuf: [4096]u8 = undefined;
    var sw = stream.writer(io, &wbuf);
    try sw.interface.writeAll(head);
    try sw.interface.flush();

    var rbuf: [4096]u8 = undefined;
    var sr = stream.reader(io, &rbuf);
    var acc: std.ArrayList(u8) = .empty;
    errdefer acc.deinit(gpa);
    while (std.mem.indexOf(u8, acc.items, "HTTP/1.1 100 Continue\r\n\r\n") == null) {
        const chunk = try sr.interface.peekGreedy(1);
        try acc.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
    }

    try sw.interface.writeAll(body);
    try sw.interface.flush();
    while (true) {
        const chunk = sr.interface.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try acc.appendSlice(gpa, chunk);
        sr.interface.toss(chunk.len);
    }
    return try acc.toOwnedSlice(gpa);
}

fn expectHardeningRejects(gpa: std.mem.Allocator, io: std.Io, port: u16, ok_jwt: []const u8, unrelated_jwt: []const u8) !void {
    var unscoped = try postMcp(gpa, io, port, unrelated_jwt, null, "{}");
    defer unscoped.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 403), unscoped.status);

    const dup_sfs = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nSec-Fetch-Site: cross-site\r\nSec-Fetch-Site: same-origin\r\nContent-Length: 0\r\n\r\n",
        .{port},
    );
    defer gpa.free(dup_sfs);
    var dup_resp = try rawRequest(gpa, io, port, dup_sfs);
    defer dup_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 403), dup_resp.status);

    for ([_][]const u8{ "/mcp?access_token=abc", "/mcp?%74oken=abc" }) |bad_target| {
        const qreq = try std.fmt.allocPrint(gpa, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n", .{ bad_target, port });
        defer gpa.free(qreq);
        var qresp = try rawRequest(gpa, io, port, qreq);
        defer qresp.deinit(gpa);
        try std.testing.expectEqual(@as(u16, 400), qresp.status);
    }

    const bad_ct = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: text/plain; x=application/json\r\nContent-Length: 2\r\n\r\n{{}}",
        .{ port, ok_jwt },
    );
    defer gpa.free(bad_ct);
    var ct_resp = try rawRequest(gpa, io, port, bad_ct);
    defer ct_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 415), ct_resp.status);

    const bad_exp = try std.fmt.allocPrint(
        gpa,
        "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nExpect: unknown-token\r\nContent-Length: 2\r\n\r\n{{}}",
        .{ port, ok_jwt },
    );
    defer gpa.free(bad_exp);
    var exp_resp = try rawRequest(gpa, io, port, bad_exp);
    defer exp_resp.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 417), exp_resp.status);
}

test "Mode 3 HTTP hardening: Expect 100-continue, post-validation sessions, and header/scope defenses" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const kp = try Ed25519.KeyPair.generateDeterministic(@splat(0x7B));
    const jwks_path = try writeTempJwks(gpa, io, kp);
    defer {
        std.Io.Dir.cwd().deleteFile(io, jwks_path) catch {};
        gpa.free(jwks_path);
    }
    const now = ra8_mcp.http_auth.currentEpochSec(io);
    const ok_pay = try std.fmt.allocPrint(
        gpa,
        "{{\"iss\":\"https://auth.example.com/\",\"aud\":\"https://mcp.example.com/mcp\",\"sub\":\"u1\",\"scope\":\"ra8:mcp:analyst\",\"exp\":{d}}}",
        .{now + 3600},
    );
    defer gpa.free(ok_pay);
    const ok_jwt = try signEd25519Jwt(gpa, kp, "k-e2e", ok_pay);
    defer gpa.free(ok_jwt);

    const unrelated_pay = try std.fmt.allocPrint(
        gpa,
        "{{\"iss\":\"https://auth.example.com/\",\"aud\":\"https://mcp.example.com/mcp\",\"sub\":\"u2\",\"scope\":\"openid profile\",\"exp\":{d}}}",
        .{now + 3600},
    );
    defer gpa.free(unrelated_pay);
    const unrelated_jwt = try signEd25519Jwt(gpa, kp, "k-e2e", unrelated_pay);
    defer gpa.free(unrelated_jwt);

    const srv = try ra8_mcp.http_server.HttpServer.init(gpa, io, .{
        .listen_address = .{ .ip4 = .loopback(0) },
        .public_url = "https://mcp.example.com/mcp",
        .auth = .{
            .jwks_file = jwks_path,
            .issuer = "https://auth.example.com/",
            .audience = "https://mcp.example.com/mcp",
            .public_url = "https://mcp.example.com/mcp",
        },
        .pool = .{ .max_sessions = 4, .session_ttl_ms = 60_000, .rate_limit_per_min = 120 },
    });
    defer srv.deinit();
    const port = srv.boundPort();
    const th = try std.Thread.spawn(.{}, serveThread, .{srv});
    defer {
        srv.stop();
        th.join();
    }

    try expectHardeningRejects(gpa, io, port, ok_jwt, unrelated_jwt);

    var bad_init = try postMcp(gpa, io, port, ok_jwt, null, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}");
    defer bad_init.deinit(gpa);
    try std.testing.expectEqual(@as(u16, 200), bad_init.status);
    try std.testing.expect(bad_init.headerValue("mcp-session-id") == null);
    try std.testing.expectEqual(@as(usize, 0), srv.pool.activeCount());

    const init_body =
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"curl\",\"version\":\"8\"}}}";
    const cont_raw = try expectContinuePost(gpa, io, port, ok_jwt, init_body);
    defer gpa.free(cont_raw);
    try std.testing.expect(std.mem.indexOf(u8, cont_raw, "HTTP/1.1 100 Continue\r\n\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, cont_raw, "HTTP/1.1 200 OK\r\n") != null);
    try std.testing.expectEqual(@as(usize, 1), srv.pool.activeCount());
}
