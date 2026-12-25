//! Packs a Locals answer's rows (RA8EMU-805): each LocalRow as the codec
//! encodes it, one length byte before it, so both ends walk the list
//! without the codec carrying arrays.
const std = @import("std");

const proto = @import("session/rpc.zig");

pub const Error = error{ Oversize, Truncated };

/// Append `row` to `out` at `at`.
pub fn put(out: []u8, at: *usize, row: proto.LocalRow) !void {
    if (at.* >= out.len) return error.Oversize;
    const body = try proto.encode(proto.LocalRow, row, out[at.* + 1 ..]);
    if (body.len > std.math.maxInt(u8)) return error.Oversize;
    out[at.*] = @intCast(body.len);
    at.* += 1 + body.len;
}

/// Walks packed rows in order; slices point into the packed bytes.
pub const Reader = struct {
    rest: []const u8,

    pub fn next(self: *Reader) !?proto.LocalRow {
        if (self.rest.len == 0) return null;
        const len: usize = self.rest[0];
        if (1 + len > self.rest.len) return error.Truncated;
        defer self.rest = self.rest[1 + len ..];
        return try proto.decode(proto.LocalRow, self.rest[1..][0..len]);
    }
};

const locals_wire = @This();

const long_name: [proto.local_name_cap]u8 = @splat('n');
const long_type: [proto.local_type_cap]u8 = @splat('t');
const widest: proto.LocalRow = .{
    .name = &long_name,
    .type_name = &long_type,
    .size = 0xFFFF_FFFF,
    .where_kind = proto.where_kinds.frame,
    .where_a = 0xFFFF_FFFF_FFFF_FFFF,
    .where_b = 0xFFFF_FFFF_FFFF_FFFF,
};

test "packed rows read back in order" {
    var out: [proto.locals_bytes]u8 = undefined;
    var at: usize = 0;
    try locals_wire.put(&out, &at, .{
        .name = "n",
        .type_name = "int",
        .size = 4,
        .where_kind = proto.where_kinds.frame,
        .where_a = @bitCast(@as(i64, 8)),
        .where_b = 0,
    });
    try locals_wire.put(&out, &at, .{
        .name = "r",
        .type_name = "",
        .size = 0,
        .where_kind = proto.where_kinds.in_register,
        .where_a = 5,
        .where_b = 0,
    });
    var reader: locals_wire.Reader = .{ .rest = out[0..at] };
    const first = (try reader.next()).?;
    try std.testing.expectEqualStrings("n", first.name);
    try std.testing.expectEqualStrings("int", first.type_name);
    try std.testing.expectEqual(@as(u32, 4), first.size);
    try std.testing.expectEqual(proto.where_kinds.frame, first.where_kind);
    try std.testing.expectEqual(@as(i64, 8), @as(i64, @bitCast(first.where_a)));
    const second = (try reader.next()).?;
    try std.testing.expectEqualStrings("r", second.name);
    try std.testing.expectEqual(@as(u8, 5), @as(u8, @truncate(second.where_a)));
    try std.testing.expectEqual(@as(?proto.LocalRow, null), try reader.next());
}

test "a full answer of the widest rows fits locals_bytes" {
    var out: [proto.locals_bytes]u8 = undefined;
    var at: usize = 0;
    for (0..proto.locals_rows) |_| {
        try locals_wire.put(&out, &at, widest);
    }
    try std.testing.expectEqual(proto.locals_bytes, at);
    try std.testing.expect(proto.local_row_bytes - 1 <= std.math.maxInt(u8));
    try std.testing.expectError(error.Oversize, locals_wire.put(&out, &at, widest));
}

test "a list cut short is truncated" {
    var out: [proto.local_row_bytes]u8 = undefined;
    var at: usize = 0;
    try locals_wire.put(&out, &at, widest);
    var reader: locals_wire.Reader = .{ .rest = out[0 .. at - 1] };
    try std.testing.expectError(error.Truncated, reader.next());
}
