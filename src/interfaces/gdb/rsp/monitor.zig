//! GDB `qRcmd,<hex>` (`monitor <cmd>`) handler for standalone and hosted stubs.
const std = @import("std");

const packet = @import("packet.zig");
const session_api = @import("ra8_session").api;

pub const Error = packet.Error;
const copy = packet.copy;
const request_error = "E00";
const exec_error = "E01";

const help_text = "ra8 monitor commands: reset, reset halt, halt, help\n";

/// Answer a `qRcmd,...` packet against an optional live session.
pub fn answer(session: ?*session_api.Session, core: session_api.Core, request: []const u8, out: []u8) Error![]const u8 {
    if (!std.mem.startsWith(u8, request, "qRcmd,")) return copy(out, request_error);
    var decoded: [128]u8 = undefined;
    const raw = decodeHex(request["qRcmd,".len..], &decoded) orelse return copy(out, request_error);
    const cmd = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.eql(u8, cmd, "help")) return encodeHex(help_text, out);
    if (std.mem.eql(u8, cmd, "reset") or std.mem.eql(u8, cmd, "reset halt")) {
        const live = session orelse return copy(out, exec_error);
        live.resetImage() catch return copy(out, exec_error);
        return copy(out, "OK");
    }
    if (std.mem.eql(u8, cmd, "halt")) {
        const live = session orelse return copy(out, exec_error);
        _ = live.interrupt(core) catch return copy(out, exec_error);
        return copy(out, "OK");
    }
    return out[0..0];
}

pub fn decodeHex(hex: []const u8, buf: []u8) ?[]const u8 {
    if (hex.len == 0 or hex.len % 2 != 0 or hex.len / 2 > buf.len) return null;
    const len = hex.len / 2;
    for (0..len) |i| {
        buf[i] = std.fmt.parseInt(u8, hex[i * 2 ..][0..2], 16) catch return null;
    }
    return buf[0..len];
}

pub fn encodeHex(text: []const u8, out: []u8) Error![]const u8 {
    if (text.len * 2 > out.len) return error.NoSpace;
    const digits = "0123456789abcdef";
    for (text, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
    return out[0 .. text.len * 2];
}

test "monitor qRcmd decodes help, rejects malformed hex, and returns empty for unknown commands" {
    var out: [256]u8 = undefined;
    const help_reply = try answer(null, .cpu0, "qRcmd,68656c70", &out);
    var decoded: [128]u8 = undefined;
    try std.testing.expectEqualStrings(help_text, decodeHex(help_reply, &decoded).?);
    try std.testing.expectEqualStrings("", try answer(null, .cpu0, "qRcmd,666f6f", &out));
    try std.testing.expectEqualStrings("E00", try answer(null, .cpu0, "qRcmd,zz", &out));
    try std.testing.expectEqualStrings("E01", try answer(null, .cpu0, "qRcmd,7265736574", &out));
}
