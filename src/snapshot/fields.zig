//! Plain state encoded field by field for snapshots (RA8EMU-658).
//!
//! Integers, enums and packed structs go as their little-endian bits, each
//! integer widened to whole bytes; bools as one byte; arrays element by
//! element; optionals as a one-byte tag and then the value; structs field by
//! field in declaration order; tagged unions as their tag and then the
//! active payload (RA8EMU-676). A pointer, untagged union or float does not
//! compile, so nothing that is wiring rather than state can slip in.
const std = @import("std");

pub const Error = error{ Truncated, BadValue };

/// `T` widened to a whole number of bytes, keeping its signedness.
fn Whole(comptime T: type) type {
    const info = @typeInfo(T).int;
    return @Int(info.signedness, (info.bits + 7) / 8 * 8);
}

pub fn write(writer: *std.Io.Writer, value: anytype) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => try writer.writeInt(Whole(T), value, .little),
        .bool => try writer.writeByte(@intFromBool(value)),
        .@"enum" => try write(writer, @backingInt(value)),
        .array => |a| if (a.child == u8) try writer.writeAll(&value) else for (value) |item| {
            try write(writer, item);
        },
        .optional => if (value) |inner| {
            try writer.writeByte(1);
            try write(writer, inner);
        } else try writer.writeByte(0),
        .@"struct" => |s| if (s.layout == .@"packed") {
            try write(writer, @as(s.backing_integer.?, @bitCast(value)));
        } else inline for (s.field_names) |name| {
            try write(writer, @field(value, name));
        },
        .@"union" => |u| {
            const Tag = u.tag_type orelse @compileError("a snapshot cannot hold untagged " ++ @typeName(T));
            try write(writer, @as(Tag, value));
            switch (value) {
                inline else => |payload| try write(writer, payload),
            }
        },
        .void => {},
        else => @compileError("a snapshot cannot hold " ++ @typeName(T)),
    }
}

/// Feeds the exact bytes `write` would emit directly into `hasher`, without I/O errors.
pub fn hash(hasher: anytype, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => {
            var buf: [@bitSizeOf(Whole(T)) / 8]u8 = undefined;
            std.mem.writeInt(Whole(T), &buf, value, .little);
            hasher.update(&buf);
        },
        .bool => hasher.update(&.{@intFromBool(value)}),
        .@"enum" => hash(hasher, @backingInt(value)),
        .array => |a| hashArray(hasher, a, value),
        .optional => hashOptional(hasher, value),
        .@"struct" => |s| hashStruct(hasher, s, value),
        .@"union" => |u| hashUnion(hasher, T, u, value),
        .void => {},
        else => @compileError("a snapshot cannot hold " ++ @typeName(T)),
    }
}

fn hashArray(hasher: anytype, comptime a: std.builtin.Type.Array, value: anytype) void {
    if (a.child == u8) {
        hasher.update(&value);
        return;
    }
    for (value) |item| {
        hash(hasher, item);
    }
}

fn hashOptional(hasher: anytype, value: anytype) void {
    if (value) |inner| {
        hasher.update(&.{1});
        hash(hasher, inner);
    } else {
        hasher.update(&.{0});
    }
}

fn hashStruct(hasher: anytype, comptime s: std.builtin.Type.Struct, value: anytype) void {
    if (s.layout == .@"packed") {
        hash(hasher, @as(s.backing_integer.?, @bitCast(value)));
        return;
    }
    inline for (s.field_names) |name| {
        hash(hasher, @field(value, name));
    }
}

fn hashUnion(hasher: anytype, comptime T: type, comptime u: std.builtin.Type.Union, value: anytype) void {
    const Tag = u.tag_type orelse @compileError("a snapshot cannot hold untagged " ++ @typeName(T));
    hash(hasher, @as(Tag, value));
    switch (value) {
        inline else => |payload| hash(hasher, payload),
    }
}

/// Where a read has got to in one section's payload.
pub const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,

    fn take(self: *Cursor, len: usize) Error![]const u8 {
        if (len > self.bytes.len - self.at) return Error.Truncated;
        defer self.at += len;
        return self.bytes[self.at..][0..len];
    }

    pub fn done(self: *const Cursor) bool {
        return self.at == self.bytes.len;
    }
};

/// A value written by `write`; a bool, tag or enum outside its type, or an
/// integer too wide for its field, is BadValue.
pub fn read(comptime T: type, cursor: *Cursor) Error!T {
    return switch (@typeInfo(T)) {
        .int => readInt(T, cursor),
        .bool => readBool(cursor),
        .@"enum" => |e| std.enums.fromInt(T, try read(e.tag_type, cursor)) orelse Error.BadValue,
        .array => readArray(T, cursor),
        .optional => |o| switch (try read(u8, cursor)) {
            0 => null,
            1 => try read(o.child, cursor),
            else => Error.BadValue,
        },
        .@"struct" => readStruct(T, cursor),
        .@"union" => readUnion(T, cursor),
        .void => {},
        else => @compileError("a snapshot cannot hold " ++ @typeName(T)),
    };
}

fn readInt(comptime T: type, cursor: *Cursor) Error!T {
    const W = Whole(T);
    const raw = try cursor.take(@bitSizeOf(W) / 8);
    return std.math.cast(T, std.mem.readInt(W, raw[0 .. @bitSizeOf(W) / 8], .little)) orelse Error.BadValue;
}

fn readBool(cursor: *Cursor) Error!bool {
    return switch (try read(u8, cursor)) {
        0 => false,
        1 => true,
        else => Error.BadValue,
    };
}

fn readArray(comptime T: type, cursor: *Cursor) Error!T {
    const a = @typeInfo(T).array;
    var out: T = undefined;
    if (a.child == u8) {
        @memcpy(&out, try cursor.take(a.len));
        return out;
    }
    for (&out) |*item| {
        item.* = try read(a.child, cursor);
    }
    return out;
}

fn readStruct(comptime T: type, cursor: *Cursor) Error!T {
    const s = @typeInfo(T).@"struct";
    if (s.layout == .@"packed") return @bitCast(try read(s.backing_integer.?, cursor));
    var out: T = undefined;
    inline for (s.field_names, s.field_types) |name, F| {
        @field(out, name) = try read(F, cursor);
    }
    return out;
}

fn readUnion(comptime T: type, cursor: *Cursor) Error!T {
    const u = @typeInfo(T).@"union";
    const Tag = u.tag_type orelse @compileError("a snapshot cannot hold untagged " ++ @typeName(T));
    const tag = try read(Tag, cursor);
    inline for (u.field_names, u.field_types) |name, F| {
        if (tag == @field(Tag, name)) return @unionInit(T, name, try read(F, cursor));
    }
    unreachable;
}

/// `value`'s fields in declaration order, leaving out the ones named in
/// `skip`: wiring such as a device or sink pointer that a struct of
/// otherwise plain state carries. A dotted name skips a field further down
/// (RA8EMU-681): "channels.listener" leaves out `listener` in every element
/// of `channels`.
pub fn writeExcept(writer: *std.Io.Writer, value: anytype, comptime skip: anytype) std.Io.Writer.Error!void {
    comptime if (!skipsResolve(@TypeOf(value), skip)) @compileError("snapshot skip path does not resolve in " ++
        @typeName(@TypeOf(value)));
    inline for (@typeInfo(@TypeOf(value)).@"struct".field_names) |name| {
        if (comptime named(name, skip)) continue;
        const inner = comptime below(name, skip);
        if (inner.len == 0) {
            try write(writer, @field(value, name));
        } else try writeInner(writer, @field(value, name), inner);
    }
}

fn writeInner(writer: *std.Io.Writer, value: anytype, comptime skip: anytype) std.Io.Writer.Error!void {
    switch (@typeInfo(@TypeOf(value))) {
        .array => for (value) |item| {
            try writeInner(writer, item, skip);
        },
        .@"struct" => try writeExcept(writer, value, skip),
        else => @compileError("a skip path runs through structs and arrays only"),
    }
}

/// Reads what `writeExcept` wrote over `out`; the skipped fields keep
/// whatever `out` already held.
pub fn readOver(cursor: *Cursor, out: anytype, comptime skip: anytype) Error!void {
    comptime if (!skipsResolve(@TypeOf(out.*), skip)) @compileError("snapshot skip path does not resolve in " ++
        @typeName(@TypeOf(out.*)));
    const info = @typeInfo(@TypeOf(out.*)).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (comptime named(name, skip)) continue;
        const inner = comptime below(name, skip);
        if (inner.len == 0) {
            @field(out.*, name) = try read(T, cursor);
        } else try readInner(cursor, &@field(out.*, name), inner);
    }
}

/// Every skip must name an existing field, including the entire dotted path.
pub fn skipsResolve(comptime T: type, comptime skip: anytype) bool {
    inline for (skip) |path| if (!pathResolves(T, path)) return false;
    return true;
}

/// A reflected inventory must classify every field once. Omitted fields
/// require a real field name and a non-empty written reason.
pub fn complete(comptime T: type, comptime saved: anytype, comptime omitted: anytype) bool {
    @setEvalBranchQuota(200_000);
    inline for (saved) |name| {
        if (!@hasField(T, name)) return false;
    }
    inline for (omitted) |one| {
        if (!@hasField(T, one.name) or one.reason.len == 0) return false;
    }
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (countClassified(name, saved, omitted) != 1) return false;
    }
    return true;
}

fn countClassified(comptime name: []const u8, comptime saved: anytype, comptime omitted: anytype) usize {
    var count: usize = 0;
    inline for (saved) |one| {
        if (std.mem.eql(u8, name, one)) count += 1;
    }
    inline for (omitted) |one| {
        if (std.mem.eql(u8, name, one.name)) count += 1;
    }
    return count;
}

fn pathResolves(comptime T: type, comptime path: []const u8) bool {
    switch (@typeInfo(T)) {
        .array => |array| return pathResolves(array.child, path),
        .@"struct" => {
            const dot = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
            if (!@hasField(T, path[0..dot])) return false;
            if (dot == path.len) return true;
            return pathResolves(@FieldType(T, path[0..dot]), path[dot + 1 ..]);
        },
        else => return false,
    }
}

fn readInner(cursor: *Cursor, out: anytype, comptime skip: anytype) Error!void {
    switch (@typeInfo(@TypeOf(out.*))) {
        .array => for (out) |*item| {
            try readInner(cursor, item, skip);
        },
        .@"struct" => try readOver(cursor, out, skip),
        else => @compileError("a skip path runs through structs and arrays only"),
    }
}

fn named(comptime name: []const u8, comptime list: anytype) bool {
    inline for (list) |item| if (std.mem.eql(u8, name, item)) return true;
    return false;
}

/// The rest of each `list` entry that starts with `name` and a dot.
fn below(comptime name: []const u8, comptime list: anytype) []const []const u8 {
    var out: []const []const u8 = &.{};
    inline for (list) |item| {
        const path: []const u8 = item;
        if (path.len > name.len + 1 and std.mem.startsWith(u8, path, name) and path[name.len] == '.') {
            out = out ++ [_][]const u8{path[name.len + 1 ..]};
        }
    }
    return out;
}

const Mode = enum(u2) { idle, busy, done };
const Flags = packed struct(u8) { a: u1 = 0, b: u3 = 0, rest: u4 = 0 };
const Sample = struct {
    small: u9,
    signed: i16,
    on: bool,
    mode: Mode,
    flags: Flags,
    list: [3]u32,
    maybe: ?u32,
    never: ?Mode,
};

test "every supported kind of field reads back as written" {
    const value: Sample = .{
        .small = 0x1A5,
        .signed = -2,
        .on = true,
        .mode = .done,
        .flags = .{ .a = 1, .b = 5, .rest = 9 },
        .list = .{ 1, 0xFFFF_FFFF, 7 },
        .maybe = 0xDEAD_BEEF,
        .never = null,
    };
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try write(&list.writer, value);
    // u9 2, i16 2, bool 1, enum 1, packed 1, array 12, optional 5, null 1.
    try std.testing.expectEqual(@as(usize, 25), list.written().len);
    var cursor: Cursor = .{ .bytes = list.written() };
    try std.testing.expectEqualDeep(value, try read(Sample, &cursor));
    try std.testing.expect(cursor.done());
}

test "a short payload is Truncated" {
    var cursor: Cursor = .{ .bytes = &.{ 1, 2, 3 } };
    try std.testing.expectError(error.Truncated, read(u32, &cursor));
}

test "a value outside its field's type is BadValue" {
    var wide: Cursor = .{ .bytes = &.{ 0xFF, 0x03 } };
    try std.testing.expectError(error.BadValue, read(u9, &wide));
    var flag: Cursor = .{ .bytes = &.{2} };
    try std.testing.expectError(error.BadValue, read(bool, &flag));
    var mode: Cursor = .{ .bytes = &.{3} };
    try std.testing.expectError(error.BadValue, read(Mode, &mode));
    var tag: Cursor = .{ .bytes = &.{ 9, 0, 0, 0, 0 } };
    try std.testing.expectError(error.BadValue, read(?u32, &tag));
}

const Why = enum(u8) { bad_size, bad_mode };
const Reason = union(enum) { stopped, spent, unsupported: Why };

test "a tagged union reads back as its tag and active payload" {
    const values = [_]Reason{ .stopped, .spent, .{ .unsupported = .bad_mode } };
    for (values) |value| {
        var list = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer list.deinit();
        try write(&list.writer, value);
        var cursor: Cursor = .{ .bytes = list.written() };
        try std.testing.expectEqual(value, try read(Reason, &cursor));
        try std.testing.expect(cursor.done());
    }
}

test "hash matches write byte-for-byte across plain structs and tagged unions" {
    const sample: Sample = .{
        .small = 0x1A5,
        .signed = -2,
        .on = true,
        .mode = .done,
        .flags = .{ .a = 1, .b = 5, .rest = 9 },
        .list = .{ 1, 0xFFFF_FFFF, 7 },
        .maybe = 0xDEAD_BEEF,
        .never = null,
    };
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try write(&list.writer, sample);
    var expected: [32]u8 = undefined;
    std.crypto.hash.Blake3.hash(list.written(), &expected, .{});
    var hasher = std.crypto.hash.Blake3.init(.{});
    hash(&hasher, sample);
    var actual: [32]u8 = undefined;
    hasher.final(&actual);
    try std.testing.expectEqualSlices(u8, &expected, &actual);

    for ([_]Reason{ .stopped, .spent, .{ .unsupported = .bad_mode } }) |value| {
        list.clearRetainingCapacity();
        try write(&list.writer, value);
        std.crypto.hash.Blake3.hash(list.written(), &expected, .{});
        hasher = std.crypto.hash.Blake3.init(.{});
        hash(&hasher, value);
        hasher.final(&actual);
        try std.testing.expectEqualSlices(u8, &expected, &actual);
    }
}

test "a union tag outside its type is BadValue" {
    var cursor: Cursor = .{ .bytes = &.{9} };
    try std.testing.expectError(error.BadValue, read(Reason, &cursor));
}

const Leaf = struct { keep: u8, wire: *const u8 };
const Holder = struct { head: u16, items: [2]Leaf, one: Leaf };
const leaf_skip = .{ "items.wire", "one.wire" };
const wire_a: u8 = 1;
const wire_b: u8 = 2;

fn holder(head: u16, keep: u8, wire: *const u8) Holder {
    const leaf: Leaf = .{ .keep = keep, .wire = wire };
    return .{ .head = head, .items = .{ leaf, .{ .keep = keep + 1, .wire = wire } }, .one = leaf };
}

test "a dotted skip leaves out a field inside structs and arrays" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try writeExcept(&list.writer, holder(7, 3, &wire_a), leaf_skip);
    try std.testing.expectEqual(@as(usize, 2 + 3), list.written().len);
    var out = holder(0, 0, &wire_b);
    var cursor: Cursor = .{ .bytes = list.written() };
    try readOver(&cursor, &out, leaf_skip);
    try std.testing.expect(cursor.done());
    try std.testing.expectEqual(@as(u16, 7), out.head);
    try std.testing.expectEqual(@as(u8, 4), out.items[1].keep);
    try std.testing.expectEqual(@as(u8, 3), out.one.keep);
    try std.testing.expect(out.items[0].wire == &wire_b and out.one.wire == &wire_b);
}

test "a skip path resolves only when every dotted part names a field" {
    try std.testing.expect(comptime skipsResolve(Holder, leaf_skip));
    try std.testing.expect(comptime skipsResolve(Holder, .{ "head", "items.keep" }));
    try std.testing.expect(comptime !skipsResolve(Holder, .{"gone"}));
    try std.testing.expect(comptime !skipsResolve(Holder, .{"items.gone"}));
    try std.testing.expect(comptime !skipsResolve(Holder, .{ "one.wire", "head.wire" }));
    try std.testing.expect(comptime !skipsResolve(Holder, .{"one."}));
    try std.testing.expect(comptime !skipsResolve(Holder, .{""}));
}

test "an inventory classifies every field exactly once and gives a reason" {
    const why = "wiring";
    try std.testing.expect(comptime complete(Leaf, .{"keep"}, .{.{ .name = "wire", .reason = why }}));
    try std.testing.expect(comptime !complete(Leaf, .{"keep"}, .{}));
    try std.testing.expect(comptime !complete(Leaf, .{ "keep", "wire" }, .{.{ .name = "wire", .reason = why }}));
    try std.testing.expect(comptime !complete(Leaf, .{"keep"}, .{.{ .name = "wire", .reason = "" }}));
    try std.testing.expect(comptime !complete(Leaf, .{ "keep", "gone" }, .{.{ .name = "wire", .reason = why }}));
    const extra = .{ .{ .name = "wire", .reason = why }, .{ .name = "gone", .reason = why } };
    try std.testing.expect(comptime !complete(Leaf, .{"keep"}, extra));
}
