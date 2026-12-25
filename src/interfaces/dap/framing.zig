//! Bounded DAP Content-Length framing, independent of packet boundaries.
const std = @import("std");

const max_body = 64 * 1024;
pub const Decoder = struct {
    header: [1024]u8 = undefined,
    used: usize = 0,
    length: ?usize = null,
    body: [max_body]u8 = undefined,
    taken: usize = 0,

    /// A message borrows body until the next push. Invalid frames end the connection.
    pub fn push(self: *Decoder, byte: u8) !?[]const u8 {
        if (self.length) |length| return self.pushBody(length, byte);
        if (self.used == self.header.len) return error.HeaderTooLong;
        self.header[self.used] = byte;
        self.used += 1;
        const header = self.header[0..self.used];
        if (!std.mem.endsWith(u8, header, "\r\n\r\n")) return null;
        errdefer self.used = 0;
        const size = try parseHeaderLength(header[0 .. header.len - 4]);
        self.used = 0;
        self.length = size;
        return null;
    }

    fn pushBody(self: *Decoder, length: usize, byte: u8) ?[]const u8 {
        self.body[self.taken] = byte;
        self.taken += 1;
        if (self.taken != length) return null;
        self.length = null;
        self.taken = 0;
        return self.body[0..length];
    }

    fn parseHeaderLength(header_block: []const u8) !usize {
        var lines = std.mem.splitSequence(u8, header_block, "\r\n");
        var length: ?usize = null;
        while (lines.next()) |line| {
            if (std.mem.indexOfAny(u8, line, "\r\n") != null) return error.BadHeader;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.BadHeader;
            if (!std.ascii.eqlIgnoreCase(line[0..colon], "Content-Length")) continue;
            if (length != null) return error.DuplicateLength;
            length = try parseLengthValue(std.mem.trim(u8, line[colon + 1 ..], " \t"));
        }
        const size = length orelse return error.MissingLength;
        if (size == 0 or size > max_body) return error.BadLength;
        return size;
    }

    fn parseLengthValue(text: []const u8) !usize {
        if (text.len == 0) return error.BadLength;
        for (text) |digit| {
            if (!std.ascii.isDigit(digit)) return error.BadLength;
        }
        return std.fmt.parseInt(usize, text, 10) catch return error.BadLength;
    }
};

pub fn write(out: *std.Io.Writer, json: []const u8) !void {
    try out.print("Content-Length: {d}\r\n\r\n{s}", .{ json.len, json });
}

test "fragmented and coalesced Content-Length frames count UTF-8 bytes" {
    var decoder: Decoder = .{};
    var count: usize = 0;
    const input =
        "Content-Length: 4\r\nContent-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n" ++
        "\"é\"Content-Length: 2\r\n\r\n{}";
    for (input) |byte| {
        if (try decoder.push(byte)) |json| {
            try std.testing.expectEqualStrings(if (count == 0) "\"é\"" else "{}", json);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "missing duplicate zero oversized and malformed lengths are rejected" {
    const cases = .{
        .{ "X: y\r\n\r\n", error.MissingLength },
        .{ "Content-Length: 2\r\nContent-Length: 2\r\n\r\n", error.DuplicateLength },
        .{ "Content-Length: 0\r\n\r\n", error.BadLength },
        .{ "Content-Length: 65537\r\n\r\n", error.BadLength },
        .{ "Content-Length: -1\r\n\r\n", error.BadLength },
        .{ "X: 1\nContent-Length: 2\r\n\r\n", error.BadHeader },
        .{ "Content-Length: 2\r\r\n\r\n", error.BadHeader },
    };
    inline for (cases) |case| {
        var decoder: Decoder = .{};
        for (case[0][0 .. case[0].len - 1]) |byte| {
            _ = try decoder.push(byte);
        }
        try std.testing.expectError(case[1], decoder.push('\n'));
    }
}
