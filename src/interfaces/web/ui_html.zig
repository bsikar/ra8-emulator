//! Embedded default schema-driven HTML workbench UI (`ra8.web.ui_html`,
//! RA8EMU-1607, RA8EMU-1743, RA8EMU-1747). Callers can override this via
//! `ServeOptions.html_override`.
const std = @import("std");

pub const default_html: []const u8 = @embedFile("ui.html");

test "default_html embeds accessible, strict-CSP Editorial Slate markup" {
    try std.testing.expect(std.mem.startsWith(u8, default_html, "<!DOCTYPE html>"));
    try std.testing.expect(std.mem.indexOf(u8, default_html, "<h1 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, default_html, "/app.css") != null);
    try std.testing.expect(std.mem.indexOf(u8, default_html, "/app.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, default_html, "<style>") == null);
    try std.testing.expect(std.mem.indexOf(u8, default_html, "<script>") == null);
}
