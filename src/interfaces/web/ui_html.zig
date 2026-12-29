//! Embedded default schema-driven HTML workbench UI (`ra8.web.ui_html`,
//! RA8EMU-1607). Callers can override this via `ServeOptions.html_override`.
const std = @import("std");

pub const default_html: []const u8 = @embedFile("ui.html");

test "default_html embeds a complete schema-driven HTML document" {
    try std.testing.expect(std.mem.startsWith(u8, default_html, "<!DOCTYPE html>"));
    try std.testing.expect(std.mem.indexOf(u8, default_html, "/api/status") != null);
    try std.testing.expect(std.mem.indexOf(u8, default_html, "/api/control") != null);
}
