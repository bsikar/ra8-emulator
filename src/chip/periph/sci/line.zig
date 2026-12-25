//! The console line the firmware printed, accumulated one transmitted byte
//! at a time.
//!
//! SCI_B hands this file every byte channel 8 actually sends
//! (src/chip/periph/sci/sci.zig), and it keeps the last finished line so the run can
//! be told what the firmware said. It is its own file for the reason the
//! RTT probe's line buffer is (src/chip/periph/rtt/line.zig): what a line is, and
//! what happens to one that never ends, is a separate question from what a
//! serial channel does with a byte.

const std = @import("std");

/// How long a line may get before it stops growing. A line past this is
/// truncated rather than wrapped onto itself, so the report never shows a
/// line the firmware did not print.
pub const limits = struct {
    pub const line: usize = 512;
};

/// Where a finished line can be sent as soon as its newline arrives.
pub const Sink = struct {
    context: ?*anyopaque = null,
    writeFn: *const fn (?*anyopaque, []const u8) anyerror!void,
};

/// Whether the host may hear the console right now. A line the host must
/// not hear is still captured for the guest-visible run; only the sink is
/// skipped.
const Mute = struct {
    context: *anyopaque,
    mutedFn: *const fn (*anyopaque) bool,
};

/// The captured console line. The last finished line is kept as a slice, not a
/// terminated buffer: nothing here crosses a C boundary.
pub const Line = struct {
    last: [limits.line]u8 = undefined,
    last_len: usize = 0,
    pending: [limits.line]u8 = undefined,
    pending_len: usize = 0,
    lines: u32 = 0,
    sink: ?Sink = null,
    sink_failed: bool = false,
    mute: ?Mute = null,

    pub fn setSink(self: *Line, sink: ?Sink) void {
        self.sink = sink;
        self.sink_failed = false;
    }

    pub fn slice(self: *const Line) []const u8 {
        return self.last[0..self.last_len];
    }

    /// Accumulate one transmitted byte. A newline latches the pending line,
    /// carriage return is dropped, and an over-long line stops growing rather
    /// than wrapping onto itself.
    pub fn feed(self: *Line, byte: u8) void {
        if (byte == '\n') {
            @memcpy(self.last[0..self.pending_len], self.pending[0..self.pending_len]);
            self.last_len = self.pending_len;
            self.pending_len = 0;
            self.lines +|= 1;
            if (self.mute) |mute| if (mute.mutedFn(mute.context)) return;
            if (self.sink) |sink| sink.writeFn(sink.context, self.slice()) catch {
                self.sink_failed = true;
            };
            return;
        }
        if (byte == '\r' or self.pending_len >= limits.line) return;
        self.pending[self.pending_len] = byte;
        self.pending_len += 1;
    }
};

const text = @This();

const Transcript = struct {
    bytes: [64]u8 = undefined,
    len: usize = 0,
};

fn collect(context: ?*anyopaque, line: []const u8) anyerror!void {
    const transcript: *Transcript = @ptrCast(@alignCast(context.?));
    @memcpy(transcript.bytes[transcript.len .. transcript.len + line.len], line);
    transcript.len += line.len;
    transcript.bytes[transcript.len] = '|';
    transcript.len += 1;
}

test "the sink receives each line when its newline arrives" {
    var transcript = Transcript{};
    var line = text.Line{};
    line.setSink(.{ .context = &transcript, .writeFn = collect });
    for ("first\nsecond") |byte| {
        line.feed(byte);
    }
    try std.testing.expectEqualStrings("first|", transcript.bytes[0..transcript.len]);
    line.feed('\n');
    try std.testing.expectEqualStrings("first|second|", transcript.bytes[0..transcript.len]);
    try std.testing.expect(!line.sink_failed);
}

test "a line is latched on the newline that finishes it" {
    var line = text.Line{};
    for ("hello, ra8d2!\r\n") |byte| {
        line.feed(byte);
    }
    try std.testing.expectEqualStrings("hello, ra8d2!", line.slice());
    try std.testing.expectEqual(@as(u32, 1), line.lines);
}

test "an unfinished line is not latched until its newline arrives" {
    var line = text.Line{};
    for ("first\nsecond") |byte| {
        line.feed(byte);
    }
    try std.testing.expectEqualStrings("first", line.slice());
    line.feed('\n');
    try std.testing.expectEqualStrings("second", line.slice());
    try std.testing.expectEqual(@as(u32, 2), line.lines);
}

test "an over-long line stops growing rather than wrapping onto itself" {
    var line = text.Line{};
    for (0..text.limits.line + 8) |_| {
        line.feed('a');
    }
    line.feed('\n');
    try std.testing.expectEqual(text.limits.line, line.slice().len);
}

test "a carriage return never reaches the line" {
    var line = text.Line{};
    for ("a\rb\n") |byte| {
        line.feed(byte);
    }
    try std.testing.expectEqualStrings("ab", line.slice());
}

test "line counter saturates at u32 max" {
    var line = text.Line{ .lines = std.math.maxInt(u32) };
    line.feed('x');
    line.feed('\n');
    try std.testing.expectEqual(std.math.maxInt(u32), line.lines);
    try std.testing.expectEqualStrings("x", line.slice());
}
