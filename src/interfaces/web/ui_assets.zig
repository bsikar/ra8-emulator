//! Embedded external static and PWA assets for `ra8.web` (`RA8EMU-1728`,
//! `RA8EMU-1743`): stylesheet, main workbench script, browser login page,
//! SVG favicon, web app manifest, and pass-through service worker.
const std = @import("std");

pub const app_css: []const u8 = @embedFile("app.css");
pub const app_js: []const u8 = @embedFile("app.js");
pub const login_html: []const u8 = @embedFile("login.html");
pub const login_js: []const u8 = @embedFile("login.js");
pub const favicon_svg: []const u8 = @embedFile("favicon.svg");
pub const manifest_json: []const u8 = @embedFile("manifest.webmanifest");
pub const sw_js: []const u8 = @embedFile("sw.js");

test "embedded static and PWA assets are non-empty and avoid file.arrayBuffer OOM" {
    try std.testing.expect(std.mem.indexOf(u8, app_css, "color-scheme: dark") != null);
    try std.testing.expect(std.mem.indexOf(u8, app_css, ":focus-visible") != null);
    try std.testing.expect(std.mem.indexOf(u8, app_js, "/api/status") != null);
    try std.testing.expect(std.mem.indexOf(u8, app_js, "/api/debug/state") != null);
    try std.testing.expect(std.mem.indexOf(u8, app_js, "/api/serial") != null);
    try std.testing.expect(std.mem.indexOf(u8, app_js, "file.arrayBuffer") == null);
    try std.testing.expect(std.mem.indexOf(u8, login_html, "login-form") != null);
    try std.testing.expect(std.mem.indexOf(u8, login_js, "/api/auth/login") != null);
    try std.testing.expect(std.mem.startsWith(u8, favicon_svg, "<svg"));
    try std.testing.expect(std.mem.indexOf(u8, manifest_json, "\"display\"") != null);
    try std.testing.expect(sw_js.len > 0);
}
