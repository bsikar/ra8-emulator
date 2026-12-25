//! The MSC target's half of the `usb` snapshot section (RA8EMU-682,
//! RA8EMU-1104): the target's plain state, then its data and sink cursors.
//!
//! The cursors point into the disk, the target's scratch reply or the
//! constant INQUIRY data, so each goes as where it points, how far in and
//! how long, and is rebuilt over the target's own buffers. Not saved: `disk`
//! (a host attachment, like an SD image). A load is two steps, so the
//! board's section can read every half before it changes anything: `read`
//! gives a `Staged` target, and `install` puts it in place.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const stick = @import("stick.zig");

const Target = stick.Target;

const skip: []const []const u8 = &.{ "disk", "data", "sink", "obs" };

const Where = enum(u8) { none, disk, scratch, inquiry };

/// A cursor as where it points, how far in and how long.
const Span = struct { where: Where = .none, offset: u32 = 0, len: u32 = 0 };

/// `target` must be the live one: its cursors are found by address.
pub fn write(writer: anytype, target: *const Target) !void {
    try fields.writeExcept(writer, target.*, skip);
    try fields.write(writer, try locate(target, target.data));
    try fields.write(writer, try locate(target, target.sink));
}

/// A target read from a payload and not yet in place: the live target with
/// the saved fields read over it, and where its two cursors go.
pub const Staged = struct {
    target: Target,
    data: Span,
    sink: Span,

    /// Whether both cursors land inside the buffers the target has; the
    /// sink only ever points into the disk.
    pub fn fits(self: *const Staged) bool {
        if (!holds(&self.target, self.data)) return false;
        if (self.sink.where != .none and self.sink.where != .disk) return false;
        return holds(&self.target, self.sink);
    }

    /// Put this target in `live`'s place, its cursors over `live`'s own
    /// buffers.
    pub fn install(self: *const Staged, live: *Target) void {
        live.* = self.target;
        live.data = base(live, self.data.where)[self.data.offset..][0..self.data.len];
        live.sink = if (self.sink.where == .disk) live.disk[self.sink.offset..][0..self.sink.len] else &.{};
    }
};

pub fn read(cursor: *fields.Cursor, live: *const Target) fields.Error!Staged {
    var target = live.*;
    try fields.readOver(cursor, &target, skip);
    const data = try fields.read(Span, cursor);
    return .{ .target = target, .data = data, .sink = try fields.read(Span, cursor) };
}

fn base(target: *const Target, where: Where) []const u8 {
    return switch (where) {
        .none => &.{},
        .disk => target.disk,
        .scratch => &target.scratch,
        .inquiry => &stick.inquiry_data,
    };
}

fn locate(target: *const Target, cursor: []const u8) error{Stray}!Span {
    if (cursor.len == 0) return .{};
    const at = @intFromPtr(cursor.ptr);
    inline for (.{ Where.disk, Where.scratch, Where.inquiry }) |where| {
        const within = base(target, where);
        const lo = @intFromPtr(within.ptr);
        if (at >= lo and at - lo <= within.len and cursor.len <= within.len - (at - lo)) {
            const offset = std.math.cast(u32, at - lo) orelse return error.Stray;
            const len = std.math.cast(u32, cursor.len) orelse return error.Stray;
            return .{ .where = where, .offset = offset, .len = len };
        }
    }
    return error.Stray;
}

fn holds(target: *const Target, span: Span) bool {
    if (span.where == .none) return span.offset == 0 and span.len == 0;
    const within = base(target, span.where);
    return span.len != 0 and span.offset <= within.len and span.len <= within.len - span.offset;
}

var disk_a: [2048]u8 = @splat(0x5A);
var disk_b: [2048]u8 = @splat(0x5A);

/// Fills `target` in place: its data cursor points into its own scratch, so
/// it must not move afterwards.
fn fill(target: *stick.Target) void {
    target.* = .{ .disk = &disk_a };
    target.phase = .data_in;
    target.tag = 0xCAFE;
    target.commands = 4;
    for (&target.scratch, 0..) |*byte, i| {
        byte.* = @intCast(i);
    }
    target.data = target.scratch[2..10];
    target.sink = disk_a[512..1024];
}

test "the target reads back with its cursors over the fresh target's buffers" {
    var target: stick.Target = undefined;
    fill(&target);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, &target);

    var fresh: stick.Target = .{ .disk = &disk_b };
    var cursor: fields.Cursor = .{ .bytes = out.written() };
    const staged = try read(&cursor, &fresh);
    try std.testing.expect(cursor.done());
    try std.testing.expect(staged.fits());
    try std.testing.expectEqual(@as(u32, 0), fresh.tag);

    staged.install(&fresh);
    try std.testing.expectEqual(@as(u32, 0xCAFE), fresh.tag);
    try std.testing.expectEqual(stick.Phase.data_in, fresh.phase);
    try std.testing.expect(fresh.disk.ptr == @as([*]u8, &disk_b));
    try std.testing.expect(fresh.data.ptr == @as([*]const u8, &fresh.scratch) + 2);
    try std.testing.expectEqual(@as(usize, 8), fresh.data.len);
    try std.testing.expect(fresh.sink.ptr == @as([*]u8, &disk_b) + 512);
    try std.testing.expectEqual(@as(usize, 512), fresh.sink.len);
}

test "a cursor into the INQUIRY data comes back into the INQUIRY data" {
    var target: stick.Target = .{ .disk = &disk_a };
    target.data = stick.inquiry_data[4..12];
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, &target);
    var fresh: stick.Target = .{};
    var cursor: fields.Cursor = .{ .bytes = out.written() };
    const staged = try read(&cursor, &fresh);
    try std.testing.expect(staged.fits());
    staged.install(&fresh);
    try std.testing.expect(fresh.data.ptr == @as([*]const u8, &stick.inquiry_data) + 4);
    try std.testing.expectEqual(@as(usize, 0), fresh.sink.len);
}

test "a cursor outside every buffer cannot be saved" {
    var target: stick.Target = .{ .disk = &disk_a };
    target.data = disk_b[0..4];
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(error.Stray, write(&out.writer, &target));
}

test "a cursor the target cannot hold does not fit, and the target is untouched" {
    var target: stick.Target = undefined;
    fill(&target);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, &target);
    var diskless: stick.Target = .{};
    var cursor: fields.Cursor = .{ .bytes = out.written() };
    const staged = try read(&cursor, &diskless);
    try std.testing.expect(!staged.fits());
    try std.testing.expectEqualDeep(stick.Target{}, diskless);
}

test "locate rejects cursor extending past end of buffer without overflow" {
    var target: stick.Target = .{ .disk = &disk_a };
    const end_ptr: [*]const u8 = @ptrCast(&disk_a[disk_a.len - 2]);
    target.data = end_ptr[0..4];
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(error.Stray, write(&out.writer, &target));
}
