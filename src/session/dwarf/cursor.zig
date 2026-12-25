//! A bounds-checked reader over one DWARF section's bytes.
//!
//! Every read either returns a value from inside `bytes` or fails with
//! `Truncated`, so a damaged or hostile section can never index past its
//! end. Integers are little-endian, as every Arm image this emulator loads.
const std = @import("std");

pub const Error = error{
    /// A read ran past the end of the bytes it was given.
    Truncated,
    /// Well-formed, but a shape this reader does not take (64-bit DWARF,
    /// an unknown form, a LEB128 wider than 64 bits).
    Unsupported,
};

pub const Cursor = struct {
    bytes: []const u8,
    /// Always at most `bytes.len`.
    at: usize = 0,

    pub fn done(self: *const Cursor) bool {
        return self.at >= self.bytes.len;
    }

    pub fn byte(self: *Cursor) Error!u8 {
        if (self.at >= self.bytes.len) return Error.Truncated;
        defer self.at += 1;
        return self.bytes[self.at];
    }

    pub fn int(self: *Cursor, comptime T: type) Error!T {
        const size = @sizeOf(T);
        const read = try self.take(size);
        return std.mem.readInt(T, read[0..size], .little);
    }

    pub fn take(self: *Cursor, count: usize) Error![]const u8 {
        if (self.bytes.len - self.at < count) return Error.Truncated;
        defer self.at += count;
        return self.bytes[self.at..][0..count];
    }

    pub fn skip(self: *Cursor, count: u64) Error!void {
        _ = try self.take(std.math.cast(usize, count) orelse return Error.Truncated);
    }

    pub fn uleb(self: *Cursor) Error!u64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        while (true) : (shift += 7) {
            if (shift >= 70) return Error.Unsupported;
            const next = try self.byte();
            if (shift == 63 and (next & 0xfe) != 0) return Error.Unsupported;
            result |= @as(u64, next & 0x7f) << @intCast(shift);
            if (next & 0x80 == 0) return result;
        }
    }

    pub fn sleb(self: *Cursor) Error!i64 {
        var result: u64 = 0;
        var shift: u32 = 0;
        var next: u8 = 0x80;
        while (next & 0x80 != 0) : (shift += 7) {
            if (shift >= 70) return Error.Unsupported;
            next = try self.byte();
            if (shift == 63) {
                if (next != 0x00 and next != 0x7f) return Error.Unsupported;
            }
            result |= @as(u64, next & 0x7f) << @intCast(shift);
        }
        if (shift < 64 and next & 0x40 != 0) result |= ~@as(u64, 0) << @intCast(shift);
        return @bitCast(result);
    }

    /// A NUL-terminated string, returned without its terminator.
    pub fn string(self: *Cursor) Error![]const u8 {
        const end = std.mem.indexOfScalarPos(u8, self.bytes, self.at, 0) orelse return Error.Truncated;
        defer self.at = end + 1;
        return self.bytes[self.at..end];
    }
};

/// The NUL-terminated string at `offset` in a string section.
pub fn stringAt(section: []const u8, offset: u64) Error![]const u8 {
    const start = std.math.cast(usize, offset) orelse return Error.Truncated;
    if (start >= section.len) return Error.Truncated;
    var cursor = Cursor{ .bytes = section, .at = start };
    return cursor.string();
}

test "cursor byte, int, take, skip, and done track bounds" {
    const data = [_]u8{ 0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc };
    var c = Cursor{ .bytes = &data };
    try std.testing.expect(!c.done());
    try std.testing.expectEqual(@as(u8, 0x12), try c.byte());
    try std.testing.expectEqual(@as(u16, 0x5634), try c.int(u16));
    try c.skip(1);
    try std.testing.expectEqualSlices(u8, &.{ 0x9a, 0xbc }, try c.take(2));
    try std.testing.expect(c.done());
    try std.testing.expectError(Error.Truncated, c.byte());
    try std.testing.expectError(Error.Truncated, c.take(1));
    try std.testing.expectError(Error.Truncated, c.skip(std.math.maxInt(u64)));
}

test "cursor uleb decodes boundaries and rejects truncated or >64-bit encodings" {
    var c0 = Cursor{ .bytes = &.{0x00} };
    try std.testing.expectEqual(@as(u64, 0), try c0.uleb());
    var c1 = Cursor{ .bytes = &.{ 0x80, 0x01 } };
    try std.testing.expectEqual(@as(u64, 128), try c1.uleb());
    var cmax = Cursor{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 } };
    try std.testing.expectEqual(std.math.maxInt(u64), try cmax.uleb());
    var ctrunc = Cursor{ .bytes = &.{ 0x80, 0x80 } };
    try std.testing.expectError(Error.Truncated, ctrunc.uleb());
    var cwide = Cursor{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02 } };
    try std.testing.expectError(Error.Unsupported, cwide.uleb());
    var c11 = Cursor{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 } };
    try std.testing.expectError(Error.Unsupported, c11.uleb());
}

test "cursor sleb decodes signed boundaries and rejects >64-bit overflow" {
    var cneg = Cursor{ .bytes = &.{0x7f} };
    try std.testing.expectEqual(@as(i64, -1), try cneg.sleb());
    var cneg2 = Cursor{ .bytes = &.{ 0x9b, 0xf1, 0x59 } };
    try std.testing.expectEqual(@as(i64, -624485), try cneg2.sleb());
    var cmax = Cursor{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00 } };
    try std.testing.expectEqual(std.math.maxInt(i64), try cmax.sleb());
    var cmin = Cursor{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7f } };
    try std.testing.expectEqual(std.math.minInt(i64), try cmin.sleb());
    var cpos_ov = Cursor{ .bytes = &.{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x01 } };
    try std.testing.expectError(Error.Unsupported, cpos_ov.sleb());
    var cneg_ov = Cursor{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7e } };
    try std.testing.expectError(Error.Unsupported, cneg_ov.sleb());
    var ctrunc = Cursor{ .bytes = &.{0x80} };
    try std.testing.expectError(Error.Truncated, ctrunc.sleb());
}

test "cursor string and stringAt handle empty, terminated, missing NUL, and OOB" {
    const sec = "foo\x00\x00bar";
    try std.testing.expectEqualStrings("foo", try stringAt(sec, 0));
    try std.testing.expectEqualStrings("", try stringAt(sec, 4));
    try std.testing.expectError(Error.Truncated, stringAt(sec, 5));
    try std.testing.expectError(Error.Truncated, stringAt(sec, sec.len));
    try std.testing.expectError(Error.Truncated, stringAt(sec, std.math.maxInt(u64)));
}
