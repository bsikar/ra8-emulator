//! Parses probe listings (`ra8_probe list --json` and legacy J-Link Commander
//! `ShowEmuList USB`) into probe USB serials.
//! The listing order is the driver's and is never an identity.
const std = @import("std");

pub const Probe = struct {
    /// The probe's USB serial number, the stable identity of an attached probe.
    serial: u64,
    product: []const u8,
};

const marker = "Serial number: ";
const product_marker = "ProductName: ";

/// Fills `out` from `text` (`ra8_probe list --json` or legacy `ShowEmuList USB`).
/// A serial listed twice makes the listing ambiguous.
pub fn parse(text: []const u8, out: []Probe) ![]Probe {
    if (extractJsonLine(text)) |json_line| {
        return parseRa8ProbeJson(json_line, out);
    }
    return parseJlinkText(text, out);
}

/// Parses `ra8_probe list --json` output into `out` without heap allocation.
pub fn parseRa8ProbeJson(text: []const u8, out: []Probe) ![]Probe {
    const line = extractJsonLine(text) orelse return error.BadListing;
    if (std.mem.indexOf(u8, line, "\"status\":\"OK\"") == null) return error.BadListing;
    const key = "\"probes\":[";
    const start_key = std.mem.indexOf(u8, line, key) orelse return error.BadListing;
    var pos: usize = start_key + key.len;
    var count: usize = 0;
    while (try nextJsonObject(line, &pos)) |obj| {
        const probe = try parseJsonProbe(obj);
        try appendUnique(out, &count, probe);
    }
    return out[0..count];
}

fn parseJlinkText(text: []const u8, out: []Probe) ![]Probe {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r ");
        if (!std.mem.startsWith(u8, line, "J-Link[")) continue;
        if (std.mem.indexOf(u8, line, "Connection: USB") == null) continue;
        try appendUnique(out, &count, try parseLine(line));
    }
    return out[0..count];
}

fn appendUnique(out: []Probe, count: *usize, probe: Probe) !void {
    for (out[0..count.*]) |seen| if (seen.serial == probe.serial) return error.DuplicateSerial;
    if (count.* == out.len) return error.TooManyProbes;
    out[count.*] = probe;
    count.* += 1;
}

fn extractJsonLine(text: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len >= 2 and line[0] == '{' and line[line.len - 1] == '}') {
            found = line;
        }
    }
    return found;
}

fn nextJsonObject(line: []const u8, pos: *usize) !?[]const u8 {
    while (pos.* < line.len and (line[pos.*] == ' ' or line[pos.*] == ',')) : (pos.* += 1) {}
    if (pos.* >= line.len or line[pos.*] == ']') return null;
    if (line[pos.*] != '{') return error.BadListing;
    const start = pos.*;
    const end = try findObjectEnd(line, start);
    pos.* = end;
    return line[start..end];
}

fn stepJsonQuote(c: u8, in_str: *bool, escaped: *bool) bool {
    if (!in_str.*) return false;
    if (escaped.*) {
        escaped.* = false;
    } else if (c == '\\') {
        escaped.* = true;
    } else if (c == '"') {
        in_str.* = false;
    }
    return true;
}

fn findObjectEnd(line: []const u8, start: usize) !usize {
    var i: usize = start;
    var depth: usize = 0;
    var in_str = false;
    var escaped = false;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (stepJsonQuote(c, &in_str, &escaped)) continue;
        if (c == '"') {
            in_str = true;
        } else if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return error.BadListing;
}

fn parseJsonProbe(obj: []const u8) !Probe {
    const raw_serial = jsonStringField(obj, "\"serial\":\"") orelse return error.BadListing;
    const serial = serialOf(raw_serial) catch return error.BadListing;
    const product = jsonStringField(obj, "\"product\":\"") orelse "";
    return .{ .serial = serial, .product = product };
}

fn jsonStringField(obj: []const u8, key: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, obj, key) orelse return null;
    const start = at + key.len;
    var i: usize = start;
    while (i < obj.len) : (i += 1) {
        if (obj[i] == '\\') {
            i += 1;
            continue;
        }
        if (obj[i] == '"') return obj[start..i];
    }
    return null;
}

fn parseLine(line: []const u8) !Probe {
    const at = std.mem.indexOf(u8, line, marker) orelse return error.BadListing;
    const digits = line[at + marker.len ..];
    const end = std.mem.indexOfScalar(u8, digits, ',') orelse digits.len;
    const serial = parseStrictDecimal(digits[0..end]) catch return error.BadListing;
    if (serial == 0) return error.BadListing;
    const name_at = std.mem.indexOf(u8, line, product_marker) orelse return .{ .serial = serial, .product = "" };
    const rest = line[name_at + product_marker.len ..];
    const name_end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
    return .{ .serial = serial, .product = rest[0..name_end] };
}

/// The serial as a USB string descriptor spells it: at least twelve digits.
pub fn format(serial: u64, out: *[20]u8) []const u8 {
    var value = serial;
    var at: usize = out.len;
    while (value != 0 or out.len - at < 12) {
        at -= 1;
        out[at] = @intCast('0' + (value % 10));
        value /= 10;
    }
    return out[at..];
}

fn parseStrictDecimal(text: []const u8) !u64 {
    if (text.len == 0) return error.BadSerial;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.BadSerial;
    }
    return std.fmt.parseInt(u64, text, 10);
}

/// Parses an operator-written serial, with or without the zero padding.
pub fn serialOf(text: []const u8) !u64 {
    if (text.len == 0 or text.len > 20) return error.BadSerial;
    const serial = parseStrictDecimal(text) catch return error.BadSerial;
    if (serial == 0) return error.BadSerial;
    return serial;
}

const emu_list = @This();

test "ShowEmuList parser extracts USB probe serials regardless of driver order" {
    const sample =
        "SEGGER J-Link Commander V8.18\r\n" ++
        "J-Link[0]: Connection: USB, Serial number: 1088957027, ProductName: J-Link-OB-RA4M2\r\n" ++
        "J-Link[1]: Connection: IP, Serial number: 999999999, ProductName: J-Link-Pro\r\n" ++
        "J-Link[2]: Connection: USB, Serial number: 1083322193, ProductName: J-Link-OB-RA4M2\r\n";
    var out: [8]emu_list.Probe = undefined;
    const listed = try emu_list.parse(sample, &out);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqual(@as(u64, 1088957027), listed[0].serial);
    try std.testing.expectEqual(@as(u64, 1083322193), listed[1].serial);
    try std.testing.expectEqualStrings("J-Link-OB-RA4M2", listed[0].product);

    var digits: [20]u8 = undefined;
    try std.testing.expectEqualStrings("001083322193", emu_list.format(listed[1].serial, &digits));
    try std.testing.expectEqual(@as(u64, 1083322193), try emu_list.serialOf("001083322193"));
    try std.testing.expectEqual(@as(u64, 1083322193), try emu_list.serialOf("1083322193"));
    try std.testing.expectError(error.BadSerial, emu_list.serialOf("0"));
    try std.testing.expectError(error.BadSerial, emu_list.serialOf("+1083322193"));
    try std.testing.expectError(error.BadSerial, emu_list.serialOf("108_3322193"));
}

test "duplicate or malformed USB probe serials are rejected" {
    var out: [4]emu_list.Probe = undefined;
    const dup =
        "J-Link[0]: Connection: USB, Serial number: 1083322193, ProductName: J-Link-OB-RA4M2\n" ++
        "J-Link[1]: Connection: USB, Serial number: 1083322193, ProductName: J-Link-OB-RA4M2\n";
    try std.testing.expectError(error.DuplicateSerial, emu_list.parse(dup, &out));
    const zero = "J-Link[0]: Connection: USB, Serial number: 0, ProductName: J-Link\n";
    try std.testing.expectError(error.BadListing, emu_list.parse(zero, &out));
}

test "ra8_probe list --json parser extracts serials and products and rejects duplicates" {
    const sample =
        "{\"status\":\"OK\",\"count\":2,\"probes\":[" ++
        "{\"vid\":\"1366\",\"pid\":\"0105\",\"serial\":\"001086567198\"," ++
        "\"transport\":\"jlink_ob_usb\",\"product\":\"J-Link OB-RA4M2\",\"vcom_path\":\"/dev/ttyACM0\"}," ++
        "{\"vid\":\"1366\",\"pid\":\"0105\",\"serial\":\"001083322193\"," ++
        "\"transport\":\"jlink_ob_usb\",\"product\":\"J-Link OB-RA4M2\"}]}\n";
    var out: [4]emu_list.Probe = undefined;
    const listed = try emu_list.parse(sample, &out);
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqual(@as(u64, 1086567198), listed[0].serial);
    try std.testing.expectEqual(@as(u64, 1083322193), listed[1].serial);
    try std.testing.expectEqualStrings("J-Link OB-RA4M2", listed[0].product);

    const dup =
        "{\"status\":\"OK\",\"count\":2,\"probes\":[" ++
        "{\"serial\":\"001083322193\",\"product\":\"A\"}," ++
        "{\"serial\":\"1083322193\",\"product\":\"B\"}]}\n";
    try std.testing.expectError(error.DuplicateSerial, emu_list.parse(dup, &out));

    const empty_ok = "{\"status\":\"OK\",\"count\":0,\"probes\":[]}\n";
    const none = try emu_list.parse(empty_ok, &out);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
