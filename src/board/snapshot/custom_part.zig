//! Versioned `.custom_part` board snapshot section (RA8EMU-1595).
//!
//! Persists mounted `CustomPart` plugin state via `saveSnapshotFn`/`loadSnapshotFn`
//! and fails closed with `UnsupportedAttachments` when a stateful plugin omits
//! snapshot hooks (unless `spec.stateless_snapshot` is explicitly set).
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

pub const Error = file.Error || fields.Error || error{
    Missing,
    WrongPart,
    UnsupportedAttachments,
    OutOfMemory,
};

pub const section_version: u8 = 1;

pub const Decoded = struct {
    payload: ?[]const u8 = null,
};

pub fn save(board: anytype, writer: anytype) !void {
    const cp = if (board.custom_part) |*mounted| mounted else return;
    if (!cp.isMounted()) return;
    if (cp.hasPartialSnapshotHooks()) return Error.UnsupportedAttachments;
    if (!cp.hasSnapshotHooks()) {
        if (!cp.spec.stateless_snapshot) return Error.UnsupportedAttachments;
        return writeSection(writer, cp.spec.name, false, &.{});
    }
    var buf: std.Io.Writer.Allocating = .init(cp.allocator);
    defer buf.deinit();
    cp.saveSnapshot(&buf.writer) catch |err| return switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => Error.BadValue,
    };
    try writeSection(writer, cp.spec.name, true, buf.written());
}

fn writeSection(writer: anytype, name: []const u8, has_payload: bool, payload: []const u8) !void {
    if (name.len > std.math.maxInt(u16) or payload.len > std.math.maxInt(u32)) return Error.BadValue;
    const total: u64 = 1 + 1 + 2 + name.len + 4 + payload.len;
    try file.writeSectionHeader(writer, .custom_part, total);
    try fields.write(writer, section_version);
    try fields.write(writer, has_payload);
    try fields.write(writer, @as(u16, @intCast(name.len)));
    try writer.writeAll(name);
    try fields.write(writer, @as(u32, @intCast(payload.len)));
    try writer.writeAll(payload);
}

pub fn prepare(board: anytype, bytes: []const u8) Error!Decoded {
    const section = try file.Reader.find(bytes, .custom_part);
    const cp = if (board.custom_part) |*mounted| mounted else {
        if (section != null) return Error.WrongPart;
        return .{};
    };
    if (!cp.isMounted()) {
        if (section != null) return Error.WrongPart;
        return .{};
    }
    if (cp.hasPartialSnapshotHooks()) return Error.UnsupportedAttachments;
    if (!cp.hasSnapshotHooks() and !cp.spec.stateless_snapshot) return Error.UnsupportedAttachments;
    const found = section orelse return Error.Missing;
    return decodePayload(cp, found.payload);
}

fn decodePayload(cp: anytype, raw: []const u8) Error!Decoded {
    var cursor: fields.Cursor = .{ .bytes = raw };
    if (try fields.read(u8, &cursor) != section_version) return Error.BadValue;
    const has_payload = try fields.read(bool, &cursor);
    const name_len = try fields.read(u16, &cursor);
    if (name_len > cursor.bytes.len - cursor.at) return Error.Truncated;
    const name = cursor.bytes[cursor.at..][0..name_len];
    cursor.at += name_len;
    if (!std.mem.eql(u8, name, cp.spec.name)) return Error.WrongPart;
    const payload_len = try fields.read(u32, &cursor);
    if (payload_len > cursor.bytes.len - cursor.at) return Error.Truncated;
    const payload = cursor.bytes[cursor.at..][0..payload_len];
    cursor.at += payload_len;
    if (!cursor.done()) return Error.BadValue;
    if (has_payload != cp.hasSnapshotHooks()) return Error.BadValue;
    return .{ .payload = if (has_payload) payload else null };
}

/// Capture live plugin bytes before mutating it in `prepare()` so uncommitted
/// loads can roll back cleanly in `Prepared.deinit()`.
pub fn captureRollback(board: anytype) Error!?[]u8 {
    const cp = if (board.custom_part) |*mounted| mounted else return null;
    if (!cp.isMounted() or !cp.hasSnapshotHooks()) return null;
    var buf: std.Io.Writer.Allocating = .init(cp.allocator);
    errdefer buf.deinit();
    cp.saveSnapshot(&buf.writer) catch |err| return switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => Error.BadValue,
    };
    return try buf.toOwnedSlice();
}

pub fn applyPayload(board: anytype, payload: []const u8) Error!void {
    const cp = if (board.custom_part) |*mounted| mounted else return Error.WrongPart;
    cp.loadSnapshot(payload) catch |err| return switch (err) {
        error.OutOfMemory => Error.OutOfMemory,
        else => Error.BadValue,
    };
}
