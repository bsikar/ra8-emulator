//! Auth login, 401 HTML login form, and static/PWA asset serving helpers for
//! `ra8.web` (`RA8EMU-1728`, `RA8EMU-1743`).
const std = @import("std");

const http = @import("http.zig");
const http_io = @import("http_io.zig");
const routes = @import("http_routes.zig");
const ui_assets = @import("ui_assets.zig");

pub fn isPublicAsset(route: http.Route) bool {
    return switch (route) {
        .asset_css, .asset_login_js, .asset_favicon, .asset_manifest => true,
        else => false,
    };
}

pub fn acceptsHtml(req: *const http.ParsedRequest) bool {
    const accept = req.headerValue("Accept") orelse return false;
    const needle = "text/html";
    if (accept.len < needle.len) return false;
    for (0..accept.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(accept[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub fn serveLoginPage(ctx: *const routes.ConnCtx) void {
    var hbuf: [512]u8 = undefined;
    const extra = std.fmt.bufPrint(
        &hbuf,
        "WWW-Authenticate: Bearer realm=\"ra8-workbench\"\r\n" ++
            "Content-Security-Policy: {s}\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n",
        .{http_io.csp_header_value},
    ) catch return;
    http_io.sendRaw(
        ctx.io(),
        ctx.stream,
        401,
        "Unauthorized",
        extra,
        "text/html; charset=utf-8",
        ui_assets.login_html,
    );
}

pub fn serveAuthLogin(ctx: *routes.ConnCtx) void {
    if (!http.checkJsonContentType(ctx.req)) {
        return ctx.fail(415, "Unsupported Media Type", "expected application/json");
    }
    const body = ctx.readBodyOrReply(routes.max_json_body_bytes, true) orelse return;
    defer ctx.gpa().free(body);
    var parsed = std.json.parseFromSlice(std.json.Value, ctx.gpa(), body, .{}) catch {
        return ctx.fail400("invalid json");
    };
    defer parsed.deinit();
    if (parsed.value != .object) return ctx.fail400("invalid login payload");
    const tok_val = parsed.value.object.get("token") orelse return ctx.fail400("missing token");
    if (tok_val != .string) return ctx.fail400("invalid token");

    const expected = ctx.server.config.auth_token orelse {
        http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", "", "{\"ok\":true}");
        return;
    };
    if (!http.constantTimeEql(tok_val.string, expected)) {
        http_io.sendUnauthorized(ctx.io(), ctx.stream);
        return;
    }
    var hbuf: [768]u8 = undefined;
    const extra = std.fmt.bufPrint(
        &hbuf,
        "Set-Cookie: {s}={s}; HttpOnly; SameSite=Strict; Path=/\r\n",
        .{ http.auth_cookie_name, expected },
    ) catch return;
    http_io.sendJson(ctx.io(), ctx.stream, 200, "OK", extra, "{\"ok\":true}");
}

pub fn serveStaticAsset(ctx: *const routes.ConnCtx, route: http.Route) void {
    const asset: struct { []const u8, []const u8 } = switch (route) {
        .asset_css => .{ "text/css; charset=utf-8", ui_assets.app_css },
        .asset_js => .{ "application/javascript; charset=utf-8", ui_assets.app_js },
        .asset_login_js => .{ "application/javascript; charset=utf-8", ui_assets.login_js },
        .asset_favicon => .{ "image/svg+xml", ui_assets.favicon_svg },
        .asset_manifest => .{ "application/manifest+json", ui_assets.manifest_json },
        .asset_sw => .{ "application/javascript; charset=utf-8", ui_assets.sw_js },
        else => return ctx.fail(404, "Not Found", "not found"),
    };
    http_io.sendRaw(
        ctx.io(),
        ctx.stream,
        200,
        "OK",
        "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n",
        asset[0],
        asset[1],
    );
}

test "http_assets classifies public assets cleanly" {
    try std.testing.expect(isPublicAsset(.asset_css));
    try std.testing.expect(isPublicAsset(.asset_favicon));
    try std.testing.expect(!isPublicAsset(.asset_js));
    try std.testing.expect(!isPublicAsset(.status));
}
