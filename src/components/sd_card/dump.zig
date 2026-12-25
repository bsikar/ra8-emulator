//! One card block as readable hex, for seeing what a firmware left behind.
//!
//! `--trace-sd` says which blocks a driver touched; it cannot say what it
//! wrote. Chasing the e-reader apps' provision wall needs both: the trace
//! shows a single write of the root directory sector, and the only way to
//! tell whether the entry in it names a cluster is to read the bytes back.
//!
//! The formatting lives here rather than in the report so it can be tested
//! without a card: `row()` fills a caller-owned buffer and hands back the
//! slice it used. A row of nothing but zeros is worth skipping rather than
//! printing, because a 512-byte block of a freshly formatted volume is
//! mostly zeros and the few rows that carry data are the whole point;
//! `blank()` is that test, and the caller decides what to do about it.

const std = @import("std");

/// Bytes per printed row. Sixteen is what a hex dump has always been, and it
/// keeps a row inside a terminal width alongside its offset and text column.
pub const row_bytes: usize = 16;

/// Widest row `row()` can produce, so a caller can size its buffer from a
/// name instead of a guess.
pub const width: usize = 96;

/// A caller-owned buffer wide enough for any row this module writes.
pub const Buffer = [width]u8;

/// Whether a row is nothing but zeros, and so not worth a line of output.
pub fn blank(bytes: []const u8) bool {
    for (bytes) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

/// One row: its offset in the block, the bytes as hex, then the same bytes as
/// text with anything unprintable shown as a dot. A short final row prints
/// the bytes it has and pads the hex column so the text column still lines up.
pub fn row(buf: *Buffer, offset: usize, bytes: []const u8) []const u8 {
    var out: std.Io.Writer = .fixed(buf);
    writeRow(&out, offset, bytes) catch return buf[0..0];
    return out.buffered();
}

fn writeRow(out: *std.Io.Writer, offset: usize, bytes: []const u8) std.Io.Writer.Error!void {
    try out.print("  {X:0>4}  ", .{offset});
    for (0..row_bytes) |index| {
        if (index < bytes.len) {
            try out.print("{X:0>2} ", .{bytes[index]});
        } else {
            try out.writeAll("   ");
        }
    }
    try out.writeAll(" |");
    for (bytes) |byte| {
        const shown: u8 = if (std.ascii.isPrint(byte)) byte else '.';
        try out.writeByte(shown);
    }
    try out.writeByte('|');
}

test "a row carries its offset, the bytes as hex, and the bytes as text" {
    var buf: Buffer = undefined;
    const bytes = [_]u8{ 'R', 'A', 'E', 'P', 'U', 'B', ' ', ' ', 'E', 'P', 'B', 0x20, 0, 0, 0, 0 };
    try std.testing.expectEqualStrings(
        "  0000  52 41 45 50 55 42 20 20 45 50 42 20 00 00 00 00  |RAEPUB  EPB ....|",
        row(&buf, 0, &bytes),
    );
}

test "the offset is where the row sits in the block" {
    var buf: Buffer = undefined;
    const out = row(&buf, 0x1E0, &[_]u8{0xAA});
    try std.testing.expect(std.mem.startsWith(u8, out, "  01E0  AA "));
}

test "a short final row pads its hex so the text column still lines up" {
    var buf: Buffer = undefined;
    var full: Buffer = undefined;
    const short = row(&buf, 0, &[_]u8{'A'});
    const whole = row(&full, 0, &(@as([row_bytes]u8, @splat('A'))));
    const bar_short = std.mem.indexOfScalar(u8, short, '|').?;
    const bar_whole = std.mem.indexOfScalar(u8, whole, '|').?;
    try std.testing.expectEqual(bar_whole, bar_short);
}

test "a byte that is not printable text shows as a dot" {
    var buf: Buffer = undefined;
    const out = row(&buf, 0, &[_]u8{ 0x00, 0x7F, 0xFF, '~' });
    try std.testing.expectEqualStrings("...~", out[out.len - 5 .. out.len - 1]);
}

test "a row of zeros is blank and anything else is not" {
    try std.testing.expect(blank(&(@as([row_bytes]u8, @splat(0)))));
    try std.testing.expect(!blank(&[_]u8{ 0, 0, 1, 0 }));
    try std.testing.expect(blank(&[_]u8{}));
}

test "the widest row still fits the buffer" {
    var buf: Buffer = undefined;
    const out = row(&buf, 0xFFFF, &(@as([row_bytes]u8, @splat(0xFF))));
    try std.testing.expect(out.len > 0);
    try std.testing.expect(out.len <= width);
}
