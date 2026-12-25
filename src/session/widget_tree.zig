//! Reader for the versioned ra8_widget debug-tree channel (RA8EMU-562).
const std = @import("std");

const core_view = @import("core_view.zig");
const target_model = @import("ra8_target_model");

pub const symbol = target_model.seam_symbols.widget_debug_tree;
/// Pre-rename symbol retained for older firmware ELF fixtures (e.g. ra8_ui_debug.elf).
pub const legacy_symbol = "ra8_widget_debug_tree";
pub const magic: u32 = 0x52385754;
const records_offset: u32 = 16;
const record_bytes: usize = 88;
/// Most records any supported version publishes (v2, RA8FW-782).
const record_limit: usize = 256;
const name_bytes: usize = 32;
const kind_bytes: usize = 16;
pub const state_bytes: usize = 24;

pub const Rect = struct { x: i32, y: i32, w: i32, h: i32 };

pub const Widget = struct {
    name: [name_bytes]u8,
    kind: [kind_bytes]u8,
    state: [state_bytes]u8,
    rect: Rect,

    pub fn nameSlice(self: *const Widget) []const u8 {
        return text(&self.name);
    }

    pub fn kindSlice(self: *const Widget) []const u8 {
        return text(&self.kind);
    }

    pub fn stateSlice(self: *const Widget) []const u8 {
        return text(&self.state);
    }
};

pub const Header = struct {
    version: u16,
    count: u16,
    generation: u32,
    truncated: bool,
};

/// Record capacity of a protocol version: v1 carries 64, v2 carries 256.
fn limitFor(version: u16) ?usize {
    return switch (version) {
        1 => 64,
        2 => record_limit,
        else => null,
    };
}

/// Check the 16-byte header and return what it publishes.
pub fn parseHeader(header: *const [records_offset]u8) error{ InvalidWidgetTree, UnsupportedWidgetTree }!Header {
    if (std.mem.readInt(u32, header[0..4], .little) != magic) return error.InvalidWidgetTree;
    const version = std.mem.readInt(u16, header[4..6], .little);
    const limit = limitFor(version) orelse return error.UnsupportedWidgetTree;
    const count = std.mem.readInt(u16, header[6..8], .little);
    if (count > limit) return error.InvalidWidgetTree;
    return .{
        .version = version,
        .count = count,
        .generation = std.mem.readInt(u32, header[8..12], .little),
        .truncated = header[12] != 0,
    };
}

/// Read one complete, published snapshot from guest memory.
pub fn read(view: core_view.View, address: u32, allocator: std.mem.Allocator) anyerror![]Widget {
    var header: [records_offset]u8 = undefined;
    try view.read(address, &header);
    const count = (try parseHeader(&header)).count;
    const widgets = try allocator.alloc(Widget, count);
    errdefer allocator.free(widgets);
    for (widgets, 0..) |*widget, index| {
        const offset = std.math.add(u32, records_offset, @intCast(index * record_bytes)) catch {
            return error.InvalidWidgetTree;
        };
        const record_address = std.math.add(u32, address, offset) catch return error.InvalidWidgetTree;
        var bytes: [record_bytes]u8 = undefined;
        try view.read(record_address, &bytes);
        @memcpy(&widget.name, bytes[0..name_bytes]);
        @memcpy(&widget.kind, bytes[name_bytes..][0..kind_bytes]);
        @memcpy(&widget.state, bytes[name_bytes + kind_bytes ..][0..state_bytes]);
        const rect_at = name_bytes + kind_bytes + state_bytes;
        widget.rect = .{
            .x = std.mem.readInt(i32, bytes[rect_at..][0..4], .little),
            .y = std.mem.readInt(i32, bytes[rect_at + 4 ..][0..4], .little),
            .w = std.mem.readInt(i32, bytes[rect_at + 8 ..][0..4], .little),
            .h = std.mem.readInt(i32, bytes[rect_at + 12 ..][0..4], .little),
        };
    }
    return widgets;
}

fn text(bytes: []const u8) []const u8 {
    return bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
}

const test_self = @This();

const test_tree = test_self;

fn test_header(version: u16, count: u16, truncated: bool) [test_tree.records_offset]u8 {
    var bytes: [test_tree.records_offset]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[0..4], test_tree.magic, .little);
    std.mem.writeInt(u16, bytes[4..6], version, .little);
    std.mem.writeInt(u16, bytes[6..8], count, .little);
    std.mem.writeInt(u32, bytes[8..12], 9, .little);
    bytes[12] = @intFromBool(truncated);
    return bytes;
}

test "v1 header holds at most 64 records" {
    const full = test_header(1, 64, false);
    try std.testing.expectEqual(@as(u16, 64), (try test_tree.parseHeader(&full)).count);
    const over = test_header(1, 65, false);
    try std.testing.expectError(error.InvalidWidgetTree, test_tree.parseHeader(&over));
}

test "v2 header holds up to 256 records and reports truncation" {
    const many = test_header(2, 200, true);
    const parsed = try test_tree.parseHeader(&many);
    try std.testing.expectEqual(
        test_tree.Header{ .version = 2, .count = 200, .generation = 9, .truncated = true },
        parsed,
    );
    const full = test_header(2, 256, false);
    try std.testing.expectEqual(@as(u16, 256), (try test_tree.parseHeader(&full)).count);
    const over = test_header(2, 257, false);
    try std.testing.expectError(error.InvalidWidgetTree, test_tree.parseHeader(&over));
}

test "unknown versions and a wrong magic are refused" {
    const v3 = test_header(3, 1, false);
    try std.testing.expectError(error.UnsupportedWidgetTree, test_tree.parseHeader(&v3));
    const v0 = test_header(0, 1, false);
    try std.testing.expectError(error.UnsupportedWidgetTree, test_tree.parseHeader(&v0));
    var bad = test_header(2, 1, false);
    bad[0] ^= 0xFF;
    try std.testing.expectError(error.InvalidWidgetTree, test_tree.parseHeader(&bad));
}
