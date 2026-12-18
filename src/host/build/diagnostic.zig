//! Zig's file:line:column diagnostics, independent of terminal styling.
const std = @import("std");

pub const Diagnostic = struct { path: []const u8, line: u32, column: u32, message: []const u8 };

pub fn parse(text: []const u8) ?Diagnostic {
    var colons = std.mem.splitScalar(u8, text, ':');
    while (colons.next()) |_| {
        const first = colons.index orelse return null;
        const line_end = std.mem.indexOfScalarPos(u8, text, first, ':') orelse return null;
        const column_end = std.mem.indexOfScalarPos(u8, text, line_end + 1, ':') orelse return null;
        const line = std.fmt.parseInt(u32, text[first..line_end], 10) catch continue;
        const column = std.fmt.parseInt(u32, text[line_end + 1 .. column_end], 10) catch continue;
        if (first <= 1 or line == 0 or column == 0) return null;
        return .{
            .path = text[0 .. first - 1],
            .line = line,
            .column = column,
            .message = std.mem.trim(u8, text[column_end + 1 ..], " \r\n"),
        };
    }
    return null;
}

const diagnostic = @This();

test "build diagnostics preserve native drive paths and message colons" {
    const linux = diagnostic.parse("src/main.zig:12:3: error: expected expression\n").?;
    try std.testing.expectEqualStrings("src/main.zig", linux.path);
    try std.testing.expectEqual(@as(u32, 12), linux.line);
    try std.testing.expectEqual(@as(u32, 3), linux.column);
    try std.testing.expectEqualStrings("error: expected expression", linux.message);
    const windows = diagnostic.parse("C:\\project space\\main.zig:42:9: error: invalid type: u8\r\n").?;
    try std.testing.expectEqualStrings("C:\\project space\\main.zig", windows.path);
    try std.testing.expectEqual(@as(u32, 42), windows.line);
    try std.testing.expect(diagnostic.parse("error: the compiler could not run") == null);
    try std.testing.expect(diagnostic.parse("file.zig:0:1: error: bad") == null);
}
