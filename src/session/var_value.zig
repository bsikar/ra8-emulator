//! Typed scalar parsing and little-endian encoding for variable writes.
const std = @import("std");
const vars = @import("dwarf/dwarf.zig").vars;

pub const ScalarKind = enum {
    signed,
    unsigned,
    float,
    boolean,
    untyped,
};

pub const EncodeError = error{
    InvalidValue,
    Overflow,
    UnsupportedWidth,
};

/// Map DWARF type info to the scalar encoding category used for input parsing.
pub fn inferKind(info: vars.TypeInfo) error{NonScalar}!ScalarKind {
    if (!info.is_scalar and info.encoding == .unknown) {
        if (info.size > 0 or info.name.len > 0) return error.NonScalar;
        return .untyped;
    }
    return switch (info.encoding) {
        .signed => .signed,
        .unsigned, .address, .utf => .unsigned,
        .float => .float,
        .boolean => .boolean,
        .unknown => .untyped,
    };
}

/// Encode `raw_value` as `width` little-endian bytes according to `kind`.
pub fn encodeValue(raw_value: []const u8, width: u32, kind: ScalarKind, out: *[8]u8) EncodeError![]const u8 {
    const val = std.mem.trim(u8, raw_value, " \t\r\n");
    if (val.len == 0) return error.InvalidValue;
    if (width != 1 and width != 2 and width != 4 and width != 8) return error.UnsupportedWidth;

    switch (kind) {
        .signed => return encodeSigned(val, width, out),
        .unsigned => return encodeUnsigned(val, width, out),
        .untyped => return encodeUntyped(val, width, out),
        .float => return encodeFloat(val, width, out),
        .boolean => return encodeBool(val, width, out),
    }
}

fn encodeSigned(val: []const u8, width: u32, out: *[8]u8) EncodeError![]const u8 {
    const parsed = std.fmt.parseInt(i64, val, 0) catch |err| return if (err == error.Overflow)
        error.Overflow
    else
        error.InvalidValue;
    const ok = switch (width) {
        1 => parsed >= std.math.minInt(i8) and parsed <= std.math.maxInt(i8),
        2 => parsed >= std.math.minInt(i16) and parsed <= std.math.maxInt(i16),
        4 => parsed >= std.math.minInt(i32) and parsed <= std.math.maxInt(i32),
        8 => true,
        else => unreachable,
    };
    if (!ok) return error.Overflow;
    std.mem.writeInt(i64, out, parsed, .little);
    return out[0..width];
}

fn encodeUnsigned(val: []const u8, width: u32, out: *[8]u8) EncodeError![]const u8 {
    if (val[0] == '-') return error.Overflow;
    const parsed = std.fmt.parseInt(u64, val, 0) catch |err| return if (err == error.Overflow)
        error.Overflow
    else
        error.InvalidValue;
    const limit: u64 = switch (width) {
        1 => std.math.maxInt(u8),
        2 => std.math.maxInt(u16),
        4 => std.math.maxInt(u32),
        8 => std.math.maxInt(u64),
        else => unreachable,
    };
    if (parsed > limit) return error.Overflow;
    std.mem.writeInt(u64, out, parsed, .little);
    return out[0..width];
}

fn encodeUntyped(val: []const u8, width: u32, out: *[8]u8) EncodeError![]const u8 {
    if (val[0] == '-') return encodeSigned(val, width, out);
    return encodeUnsigned(val, width, out);
}

fn encodeFloat(val: []const u8, width: u32, out: *[8]u8) EncodeError![]const u8 {
    const wants_inf = std.ascii.eqlIgnoreCase(val, "inf") or
        std.ascii.eqlIgnoreCase(val, "+inf") or
        std.ascii.eqlIgnoreCase(val, "-inf");
    switch (width) {
        4 => {
            const f = std.fmt.parseFloat(f32, val) catch return error.InvalidValue;
            if (!wants_inf and std.math.isInf(f)) return error.Overflow;
            std.mem.writeInt(u32, out[0..4], @bitCast(f), .little);
            return out[0..4];
        },
        8 => {
            const f = std.fmt.parseFloat(f64, val) catch return error.InvalidValue;
            if (!wants_inf and std.math.isInf(f)) return error.Overflow;
            std.mem.writeInt(u64, out, @bitCast(f), .little);
            return out[0..8];
        },
        else => return error.UnsupportedWidth,
    }
}

fn encodeBool(val: []const u8, width: u32, out: *[8]u8) EncodeError![]const u8 {
    @memset(out, 0);
    if (std.ascii.eqlIgnoreCase(val, "true")) {
        out[0] = 1;
        return out[0..width];
    }
    if (std.ascii.eqlIgnoreCase(val, "false")) {
        out[0] = 0;
        return out[0..width];
    }
    const parsed = std.fmt.parseInt(i64, val, 0) catch |err| return if (err == error.Overflow)
        error.Overflow
    else
        error.InvalidValue;
    if (parsed != 0 and parsed != 1) return error.Overflow;
    out[0] = @intCast(parsed);
    return out[0..width];
}

test "var_value inferKind maps DWARF encodings and rejects non-scalars" {
    try std.testing.expectEqual(ScalarKind.signed, try inferKind(.{ .is_scalar = true, .encoding = .signed }));
    try std.testing.expectEqual(ScalarKind.unsigned, try inferKind(.{ .is_scalar = true, .encoding = .address }));
    try std.testing.expectEqual(ScalarKind.float, try inferKind(.{ .is_scalar = true, .encoding = .float }));
    try std.testing.expectEqual(ScalarKind.boolean, try inferKind(.{ .is_scalar = true, .encoding = .boolean }));
    try std.testing.expectEqual(ScalarKind.untyped, try inferKind(.{ .is_scalar = false, .encoding = .unknown }));
    try std.testing.expectError(
        error.NonScalar,
        inferKind(.{ .is_scalar = false, .encoding = .unknown, .size = 16 }),
    );
    try std.testing.expectError(
        error.NonScalar,
        inferKind(.{ .is_scalar = false, .encoding = .unknown, .name = "MyStruct" }),
    );
}

test "var_value encodeValue handles signed, unsigned, and untyped boundaries" {
    var buf: [8]u8 = undefined;
    try std.testing.expectError(EncodeError.InvalidValue, encodeValue("   \t ", 4, .signed, &buf));
    try std.testing.expectError(EncodeError.UnsupportedWidth, encodeValue("1", 3, .signed, &buf));
    const s1 = try encodeValue(" -128 ", 1, .signed, &buf);
    try std.testing.expectEqualSlices(u8, &.{0x80}, s1);
    try std.testing.expectError(EncodeError.Overflow, encodeValue("-129", 1, .signed, &buf));
    try std.testing.expectError(EncodeError.Overflow, encodeValue("128", 1, .signed, &buf));
    const u2_bytes = try encodeValue("0xFFFF", 2, .unsigned, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF }, u2_bytes);
    try std.testing.expectError(EncodeError.Overflow, encodeValue("-1", 4, .unsigned, &buf));
    try std.testing.expectError(EncodeError.Overflow, encodeValue("0x10000", 2, .unsigned, &buf));
    const unt = try encodeValue("-2", 2, .untyped, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0xFE, 0xFF }, unt);
}

test "var_value encodeValue handles float widths, inf overflow, and booleans" {
    var buf: [8]u8 = undefined;
    try std.testing.expectError(EncodeError.UnsupportedWidth, encodeValue("1.5", 2, .float, &buf));
    const f4 = try encodeValue("1.5", 4, .float, &buf);
    try std.testing.expectEqual(@as(f32, 1.5), @as(f32, @bitCast(std.mem.readInt(u32, f4[0..4], .little))));
    try std.testing.expectError(EncodeError.Overflow, encodeValue("1e50", 4, .float, &buf));
    const inf4 = try encodeValue("-inf", 4, .float, &buf);
    try std.testing.expect(std.math.isNegativeInf(@as(f32, @bitCast(std.mem.readInt(u32, inf4[0..4], .little)))));
    const b_true = try encodeValue("TRUE", 4, .boolean, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0 }, b_true);
    const b_zero = try encodeValue("0", 2, .boolean, &buf);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0 }, b_zero);
    try std.testing.expectError(EncodeError.Overflow, encodeValue("2", 1, .boolean, &buf));
    try std.testing.expectError(EncodeError.InvalidValue, encodeValue("yes", 1, .boolean, &buf));
}
