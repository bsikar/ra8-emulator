//! The text a drained RTT ring turns into: carriage returns dropped, lines
//! latched on a newline, and the unfinished tail kept rather than lost.
//!
//! Split from rtt.zig so the drain owns the ring and this owns the words. The
//! shape follows sci.zig's console capture, with two differences dev's model
//! does not have. A line the firmware never terminated is still readable at
//! the end of the run, where dev drops it: a banner printed without a trailing
//! newline simply never appears there. And an over-long line is counted apart
//! from the lines the firmware actually ended, so a report cannot claim a line
//! that was really the model running out of buffer.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const limits = struct {
    /// Characters buffered before the model gives up waiting for a newline.
    pub const line: usize = 240;
};

pub const Line = struct {
    last: [limits.line]u8 = undefined,
    last_len: usize = 0,
    held: [limits.line]u8 = undefined,
    held_len: usize = 0,
    /// Lines the firmware ended with a newline.
    lines: u32 = 0,
    /// Lines this model ended because the buffer was full.
    wrapped: u32 = 0,

    /// The newest completed line.
    pub fn slice(self: *const Line) []const u8 {
        return self.last[0..self.last_len];
    }

    /// Text drained but not yet terminated.
    pub fn pending(self: *const Line) []const u8 {
        return self.held[0..self.held_len];
    }

    /// Accumulate one drained byte.
    pub fn feed(self: *Line, byte: u8) void {
        if (byte == '\r') return;
        if (byte == '\n') {
            self.latch();
            self.lines +|= 1;
            return;
        }
        if (self.held_len == limits.line) {
            self.latch();
            self.wrapped +|= 1;
        }
        self.held[self.held_len] = byte;
        self.held_len += 1;
    }

    fn latch(self: *Line) void {
        @memcpy(self.last[0..self.held_len], self.held[0..self.held_len]);
        self.last_len = self.held_len;
        self.held_len = 0;
    }

    pub fn quiet(self: *const Line) bool {
        return self.lines == 0 and self.wrapped == 0 and self.held_len == 0;
    }
};

const text = chip_root.periph.rtt.line;

fn test_feed(line: *text.Line, bytes: []const u8) void {
    for (bytes) |byte| {
        line.feed(byte);
    }
}

test "a newline latches a line" {
    var line = text.Line{};
    test_feed(&line, "boot\n");
    try std.testing.expectEqual(@as(u32, 1), line.lines);
    try std.testing.expectEqualStrings("boot", line.slice());
}

test "a carriage return is not part of the line" {
    var line = text.Line{};
    test_feed(&line, "boot\r\n");
    try std.testing.expectEqualStrings("boot", line.slice());
}

test "text with no newline is still readable, where dev drops it" {
    var line = text.Line{};
    test_feed(&line, "half a banner");
    try std.testing.expectEqual(@as(u32, 0), line.lines);
    try std.testing.expectEqualStrings("half a banner", line.pending());
}

test "an over-long line is latched and counted apart from real lines" {
    var line = text.Line{};
    for (0..text.limits.line + 1) |_| {
        line.feed('x');
    }
    try std.testing.expectEqual(@as(u32, 0), line.lines);
    try std.testing.expectEqual(@as(u32, 1), line.wrapped);
    try std.testing.expectEqual(@as(usize, text.limits.line), line.slice().len);
    try std.testing.expectEqual(@as(usize, 1), line.pending().len);
}

test "the byte that forced the wrap starts the next line" {
    var line = text.Line{};
    for (0..text.limits.line) |_| {
        line.feed('x');
    }
    line.feed('y');
    try std.testing.expectEqualStrings("y", line.pending());
}

test "a second line replaces the first" {
    var line = text.Line{};
    test_feed(&line, "one\ntwo\n");
    try std.testing.expectEqual(@as(u32, 2), line.lines);
    try std.testing.expectEqualStrings("two", line.slice());
}

test "an empty line still counts" {
    var line = text.Line{};
    test_feed(&line, "\n");
    try std.testing.expectEqual(@as(u32, 1), line.lines);
    try std.testing.expectEqualStrings("", line.slice());
}

test "a fresh assembler is quiet" {
    var line = text.Line{};
    try std.testing.expect(line.quiet());
    line.feed('a');
    try std.testing.expect(!line.quiet());
}

test "line and wrap counters saturate at max u32 without overflow" {
    var line = text.Line{ .lines = std.math.maxInt(u32), .wrapped = std.math.maxInt(u32) };
    line.feed('\n');
    try std.testing.expectEqual(std.math.maxInt(u32), line.lines);
    for (0..text.limits.line + 1) |_| {
        line.feed('x');
    }
    try std.testing.expectEqual(std.math.maxInt(u32), line.wrapped);
}
