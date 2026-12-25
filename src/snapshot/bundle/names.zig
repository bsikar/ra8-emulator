//! Portable archive leaf names shared by the reader and writer.
const std = @import("std");

pub fn check(leaf: []const u8) !void {
    if (leaf.len == 0 or leaf.len > 96) return error.InvalidName;
    if (leaf[leaf.len - 1] == '.') return error.InvalidName;
    var prev: u8 = 0;
    for (leaf) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-' and c != '_') {
            return error.InvalidName;
        }
        if (c == '.' and prev == '.') return error.InvalidName;
        prev = c;
    }
}

test "leaf names reject dot traversal and trailing dots" {
    try check("events-0");
    try check("chunk_01.bin");
    const bad = [_][]const u8{ "", ".", "..", "a..b", "..hidden", "events-0.", "foo/bar", "a\\b" };
    for (bad) |leaf| {
        try std.testing.expectError(error.InvalidName, check(leaf));
    }
}
