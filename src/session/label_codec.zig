//! Versioned debugger metadata stored in session bundles.
const std = @import("std");

const Core = @import("event/stream.zig").Core;
const labels = @import("labels.zig");

const version = 1;
const prefix_len = 12;
const entry_len = prefix_len + labels.max_name;
const binary_cap = 1 + labels.capacity * entry_len;
const base64 = std.base64.standard;
pub const text_cap = base64.Encoder.calcSize(binary_cap);

pub fn encode(map: *const labels.Map, out: *[text_cap]u8) ?[]const u8 {
    if (map.len == 0) return null;
    var binary: [binary_cap]u8 = undefined;
    binary[0] = version;
    var end: usize = 1;
    const count = @min(map.len, labels.capacity);
    for (map.entries[0..count]) |*entry| {
        put(binary[end..][0..entry_len], entry);
        end += entry_len;
    }
    return base64.Encoder.encode(out, binary[0..end]);
}

fn put(into: *[entry_len]u8, entry: *const labels.Entry) void {
    const scope = entry.key.frame;
    into[0] = @backingInt(entry.key.core);
    into[1] = if (scope) |frame| @backingInt(frame.storage) else 0xff;
    into[2] = if (scope) |frame| frame.register else 0;
    into[3] = entry.width;
    std.mem.writeInt(u32, into[4..8], entry.key.address, .little);
    std.mem.writeInt(u32, into[8..12], if (scope) |frame| frame.entry else 0, .little);
    @memcpy(into[prefix_len..], &entry.bytes);
}

pub fn decode(encoded: ?[]const u8) !labels.Map {
    var map: labels.Map = .{};
    const text = encoded orelse return map;
    const len = try base64.Decoder.calcSizeForSlice(text);
    if (len <= 1 or len > binary_cap or (len - 1) % entry_len != 0) return error.InvalidLabels;
    var binary: [binary_cap]u8 = undefined;
    try base64.Decoder.decode(binary[0..len], text);
    if (binary[0] != version) return error.InvalidLabels;
    var pos: usize = 1;
    while (pos < len) : (pos += entry_len) {
        try take(&map, binary[pos..][0..entry_len]);
    }
    return map;
}

fn take(map: *labels.Map, bytes: *const [entry_len]u8) !void {
    const core = std.enums.fromInt(Core, bytes[0]) orelse return error.InvalidLabels;
    const scope: ?labels.Scope = if (bytes[1] == 0xff) null else .{
        .entry = std.mem.readInt(u32, bytes[8..12], .little),
        .storage = std.enums.fromInt(labels.Storage, bytes[1]) orelse return error.InvalidLabels,
        .register = bytes[2],
    };
    const key: labels.Key = .{ .core = core, .address = std.mem.readInt(u32, bytes[4..8], .little), .frame = scope };
    const name = std.mem.sliceTo(bytes[prefix_len..entry_len], 0);
    if (name.len == 0 or map.at(key) != null) return error.InvalidLabels;
    try map.set(key, name, bytes[3]);
}

const test_self = @This();

const codec = test_self;

test "session label encoding preserves core, address, frame storage and names" {
    var map: labels.Map = .{};
    const global: labels.Key = .{ .core = .cpu0, .address = 0x20000000 };
    const local: labels.Key = .{
        .core = .cpu1,
        .address = 12,
        .frame = .{ .entry = 0x8000040, .storage = .register_offset, .register = 7 },
    };
    try map.set(global, "counter", 4);
    try map.set(local, "cursor", 2);
    var buffer: [codec.text_cap]u8 = undefined;
    const decoded = try codec.decode(codec.encode(&map, &buffer));
    try std.testing.expectEqualStrings("counter", decoded.at(global).?.name());
    try std.testing.expectEqualStrings("cursor", decoded.at(local).?.name());
    try std.testing.expectEqual(@as(u8, 2), decoded.at(local).?.width);
    try std.testing.expectEqual(@as(usize, 0), (try codec.decode(null)).len);
    try std.testing.expectError(error.InvalidLabels, codec.decode("AA=="));
}

test "label_codec rejects bad versions, invalid enums, and round-trips full capacity" {
    var empty: labels.Map = .{};
    var out: [codec.text_cap]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), codec.encode(&empty, &out));

    var raw: [1 + entry_len]u8 = @splat(0);
    var b64_buf: [base64.Encoder.calcSize(1 + entry_len)]u8 = undefined;
    raw[0] = version + 1;
    try std.testing.expectError(error.InvalidLabels, codec.decode(base64.Encoder.encode(&b64_buf, &raw)));

    raw[0] = version;
    raw[1] = 0xfe;
    raw[2] = 0xff;
    raw[1 + prefix_len] = 'x';
    try std.testing.expectError(error.InvalidLabels, codec.decode(base64.Encoder.encode(&b64_buf, &raw)));

    raw[1] = 0;
    raw[2] = 0x77;
    try std.testing.expectError(error.InvalidLabels, codec.decode(base64.Encoder.encode(&b64_buf, &raw)));

    var full: labels.Map = .{};
    for (0..labels.capacity) |idx| {
        var name_buf: [16]u8 = undefined;
        const lbl = try std.fmt.bufPrint(&name_buf, "sym_{d}", .{idx});
        try full.set(.{ .core = if (idx % 2 == 0) .cpu0 else .cpu1, .address = @intCast(idx * 4) }, lbl, 4);
    }
    const enc = codec.encode(&full, &out) orelse return error.EncodeFailed;
    try std.testing.expectEqual(@as(usize, labels.capacity), (try codec.decode(enc)).len);
}
