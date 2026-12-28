//! The GDB remote serial protocol's framing: `$payload#cs`, where `cs` is
//! the payload's byte sum mod 256 in two lower-case hex digits, plus the
//! one-byte replies around it (`+` ack, `-` resend, 0x03 interrupt).
//!
//! Inside a payload `$`, `#`, `}` and `*` are escaped as `}` followed by the
//! byte xor 0x20. The stub never run-length encodes what it sends, and gdb
//! never run-length encodes what it sends to a stub, so `*` is only ever
//! seen escaped.
//!
//! Pure bytes in, bytes out: no socket, no engine. The server loop owns the
//! wire and the dispatcher owns what a payload means.
const std = @import("std");

pub const Error = error{NoSpace};

/// Copy `text` into `out`, returning the written subslice or `error.NoSpace`.
pub fn copy(out: []u8, text: []const u8) Error![]const u8 {
    if (text.len > out.len) return error.NoSpace;
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

pub const ack: u8 = '+';
pub const resend: u8 = '-';
pub const interrupt: u8 = 0x03;

const start: u8 = '$';
const end: u8 = '#';
const escape: u8 = '}';
const flip: u8 = 0x20;

/// The payload's byte sum mod 256, the value the two hex digits carry.
pub fn checksum(payload: []const u8) u8 {
    var sum: u8 = 0;
    for (payload) |byte| {
        sum +%= byte;
    }
    return sum;
}

fn needsEscape(byte: u8) bool {
    return byte == start or byte == end or byte == escape or byte == '*';
}

/// Frames `payload` into `out` as `$escaped#cs` and returns the bytes
/// written. The checksum covers the escaped bytes, as sent.
pub fn frame(out: []u8, payload: []const u8) Error![]u8 {
    var at: usize = 0;
    try put(out, &at, start);
    var sum: u8 = 0;
    for (payload) |byte| {
        if (needsEscape(byte)) {
            try put(out, &at, escape);
            try put(out, &at, byte ^ flip);
            sum +%= escape +% (byte ^ flip);
        } else {
            try put(out, &at, byte);
            sum +%= byte;
        }
    }
    try put(out, &at, end);
    const digits = std.fmt.hex(sum);
    try put(out, &at, digits[0]);
    try put(out, &at, digits[1]);
    return out[0..at];
}

fn put(out: []u8, at: *usize, byte: u8) Error!void {
    if (at.* >= out.len) return error.NoSpace;
    out[at.*] = byte;
    at.* += 1;
}

/// What one byte off the wire completed, if anything.
pub const Event = union(enum) {
    ack,
    resend,
    interrupt,
    /// A whole packet whose checksum held. The slice is the unescaped
    /// payload and lives until the next `push`.
    packet: []const u8,
    /// A whole packet whose checksum did not hold: answer with `-`.
    corrupt,
    /// A packet longer than the reader's buffer: answer with `-`.
    overflow,
};

const State = enum { idle, body, escaped, high, low };

/// Turns the byte stream from gdb into events, one byte at a time, so the
/// server can feed it whatever a read returned without framing it first.
pub const Reader = struct {
    buffer: []u8,
    len: usize = 0,
    state: State = .idle,
    sum: u8 = 0,
    sent: ?u8 = null,
    spilled: bool = false,
    malformed: bool = false,

    pub fn init(buffer: []u8) Reader {
        return .{ .buffer = buffer };
    }

    pub fn push(self: *Reader, byte: u8) ?Event {
        switch (self.state) {
            .idle => return self.idle(byte),
            .body => self.body(byte),
            .escaped => self.escaped(byte),
            .high => {
                self.sent = hexValue(byte);
                self.state = .low;
            },
            .low => return self.finish(byte),
        }
        return null;
    }

    fn idle(self: *Reader, byte: u8) ?Event {
        switch (byte) {
            ack => return .ack,
            resend => return .resend,
            interrupt => return .interrupt,
            start => self.startPacket(),
            else => {},
        }
        return null;
    }

    fn startPacket(self: *Reader) void {
        self.len = 0;
        self.sum = 0;
        self.sent = null;
        self.spilled = false;
        self.malformed = false;
        self.state = .body;
    }

    fn body(self: *Reader, byte: u8) void {
        switch (byte) {
            start => self.startPacket(),
            end => self.state = .high,
            escape => {
                self.sum +%= byte;
                self.state = .escaped;
            },
            else => {
                self.sum +%= byte;
                self.keep(byte);
            },
        }
    }

    fn escaped(self: *Reader, byte: u8) void {
        switch (byte) {
            start => self.startPacket(),
            end => {
                self.malformed = true;
                self.state = .high;
            },
            else => {
                self.sum +%= byte;
                self.keep(byte ^ flip);
                self.state = .body;
            },
        }
    }

    fn keep(self: *Reader, byte: u8) void {
        if (self.len >= self.buffer.len) {
            self.spilled = true;
            return;
        }
        self.buffer[self.len] = byte;
        self.len += 1;
    }

    fn finish(self: *Reader, byte: u8) Event {
        self.state = .idle;
        if (self.spilled) return .overflow;
        if (self.malformed) return .corrupt;
        const high = self.sent orelse return .corrupt;
        const low = hexValue(byte) orelse return .corrupt;
        if ((high << 4) | low != self.sum) return .corrupt;
        return .{ .packet = self.buffer[0..self.len] };
    }
};

fn hexValue(byte: u8) ?u8 {
    return std.fmt.charToDigit(byte, 16) catch null;
}

fn readAll(reader: *Reader, bytes: []const u8) ?Event {
    var last: ?Event = null;
    for (bytes) |byte| {
        if (reader.push(byte)) |event| last = event;
    }
    return last;
}

// gdb's own examples: `$OK#9a` and the empty reply `$#00`.
test "a frame carries the payload's byte sum in lower-case hex" {
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("$OK#9a", try frame(&out, "OK"));
    try std.testing.expectEqualStrings("$#00", try frame(&out, ""));
    try std.testing.expectEqual(@as(u8, 0x9a), checksum("OK"));
}

// `#` is 0x23 and goes out as `}` then 0x03; the sum covers what was sent.
test "framing escapes the four reserved bytes" {
    var out: [32]u8 = undefined;
    const framed = try frame(&out, "a#b$c}d*");
    try std.testing.expectEqualStrings("$a}\x03b}\x04c}]d}\x0a#", framed[0 .. framed.len - 2]);
    const body = framed[1 .. framed.len - 3];
    const digits = std.fmt.hex(checksum(body));
    try std.testing.expectEqualSlices(u8, &digits, framed[framed.len - 2 ..]);
}

test "a frame that does not fit reports no space" {
    var out: [5]u8 = undefined;
    try std.testing.expectError(error.NoSpace, frame(&out, "OK"));
}

test "the reader returns a packet whose checksum holds" {
    var buffer: [64]u8 = undefined;
    var reader = Reader.init(&buffer);
    const event = readAll(&reader, "$qSupported:multiprocess+#c6").?;
    try std.testing.expectEqualStrings("qSupported:multiprocess+", event.packet);
}

test "the reader flags a packet whose checksum is wrong" {
    var buffer: [64]u8 = undefined;
    var reader = Reader.init(&buffer);
    try std.testing.expectEqual(Event.corrupt, readAll(&reader, "$OK#9b").?);
    try std.testing.expectEqual(Event.corrupt, readAll(&reader, "$OK#9z").?);
}

test "the reader unescapes what frame escaped" {
    var out: [64]u8 = undefined;
    var buffer: [64]u8 = undefined;
    var reader = Reader.init(&buffer);
    const raw = "X22000054,4:\x23\x24\x7d\x2a";
    const event = readAll(&reader, try frame(&out, raw)).?;
    try std.testing.expectEqualStrings(raw, event.packet);
}

test "single bytes outside a packet are acks, resends and interrupts" {
    var buffer: [8]u8 = undefined;
    var reader = Reader.init(&buffer);
    try std.testing.expectEqual(Event.ack, reader.push('+').?);
    try std.testing.expectEqual(Event.resend, reader.push('-').?);
    try std.testing.expectEqual(Event.interrupt, reader.push(0x03).?);
    try std.testing.expectEqual(@as(?Event, null), reader.push('x'));
}

test "an ack and a packet in one read come out in order" {
    var buffer: [16]u8 = undefined;
    var reader = Reader.init(&buffer);
    var seen: [2]Event = undefined;
    var count: usize = 0;
    for ("+$?#3f") |byte| {
        if (reader.push(byte)) |event| {
            seen[count] = event;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(Event.ack, seen[0]);
    try std.testing.expectEqualStrings("?", seen[1].packet);
}

test "a packet longer than the buffer is an overflow, and the next one reads" {
    var buffer: [4]u8 = undefined;
    var reader = Reader.init(&buffer);
    var out: [32]u8 = undefined;
    try std.testing.expectEqual(Event.overflow, readAll(&reader, try frame(&out, "m22000000,40")).?);
    try std.testing.expectEqualStrings("g", readAll(&reader, "$g#67").?.packet);
}

test "reader rejects invalid high checksum hex nibble even when sum has 0xf0 high nibble" {
    var storage: [16]u8 = undefined;
    var reader = Reader.init(&storage);
    // 'O' (0x4f) + 'O' (0x4f) + 'R' (0x52) = 0xf0.
    try std.testing.expectEqual(Event.corrupt, readAll(&reader, "$OOR#z0").?);
    const ok = readAll(&reader, "$OOR#f0").?;
    try std.testing.expectEqualStrings("OOR", ok.packet);
}

test "reader resyncs on unescaped dollar and rejects truncated escape before terminator" {
    var storage: [16]u8 = undefined;
    var reader = Reader.init(&storage);
    const resynced = readAll(&reader, "$ab$OK#9a").?;
    try std.testing.expectEqualStrings("OK", resynced.packet);
    const resynced_esc = readAll(&reader, "$a}$OK#9a").?;
    try std.testing.expectEqualStrings("OK", resynced_esc.packet);
    // 'a' (0x61) + '}' (0x7d) = 0xde; unescaped '#' after '}' must still be corrupt.
    try std.testing.expectEqual(Event.corrupt, readAll(&reader, "$a}#de").?);
    const after = readAll(&reader, "$OK#9a").?;
    try std.testing.expectEqualStrings("OK", after.packet);
}
