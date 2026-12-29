//! Active command bytes and counters, without undefined buffer tails.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const Modem = @import("modem.zig").Modem;

pub fn writePayload(writer: *std.Io.Writer, modem: *const Modem) !void {
    if (modem.len > modem.line.len or modem.custom_count > modem.custom_entries.len) return error.BadValue;
    var copy = modem.*;
    @memset(copy.line[copy.len..], 0);
    @memset(&copy.reply_buf, 0);
    for (copy.custom_entries[copy.custom_count..]) |*entry| {
        entry.* = .{};
    }
    try fields.write(writer, copy);
}

pub fn readPayload(modem: *Modem, cursor: *fields.Cursor) fields.Error!void {
    const copy = try fields.read(Modem, cursor);
    if (!cursor.done() or copy.len > copy.line.len or copy.custom_count > copy.custom_entries.len) {
        return error.BadValue;
    }
    modem.* = copy;
}

test "attachment strict modem snapshot canonical tail and next reply" {
    var source: Modem = .{};
    _ = source.feed('A');
    _ = source.feed('T');
    @memset(source.line[source.len..], 0xa5);
    var saved = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer saved.deinit();
    try writePayload(&saved.writer, &source);
    var target: Modem = .{};
    var cursor: fields.Cursor = .{ .bytes = saved.written() };
    try readPayload(&target, &cursor);
    for (target.line[target.len..]) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(u8, 0xa5), source.line[source.len]);
    try std.testing.expectEqualSlices(u8, source.feed(13), target.feed(13));
}

test "attachment strict modem invalid count and trailing byte preserve target" {
    var target: Modem = .{ .line = @splat(0x55), .len = 2, .answered = 7 };
    const before = target;
    for ([_]usize{ 1, 65 }) |count| {
        const source: Modem = .{ .line = @splat(0), .len = count };
        var saved = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer saved.deinit();
        try fields.write(&saved.writer, source);
        if (count == 1) try saved.writer.writeByte(0);
        var cursor: fields.Cursor = .{ .bytes = saved.written() };
        try std.testing.expectError(error.BadValue, readPayload(&target, &cursor));
        try std.testing.expectEqualDeep(before, target);
    }
}
