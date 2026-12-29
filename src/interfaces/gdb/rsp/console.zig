//! Firmware printf for gdb's console: what ITM port 0 was sent during a
//! resume goes to gdb as `O` packets, ahead of the stop reply.
//!
//! An `O` packet carries console text as hex, two digits a byte, and gdb
//! takes them only while the target runs, so they go out between a `c`,
//! `s` or `vCont` and its stop reply. The text is then forgotten, so the
//! session's own `itm:` lines do not repeat it when the connection ends.
const std = @import("std");

const itm = @import("ra8_chip").periph.itm;
const packet = @import("packet.zig");
const session_api = @import("ra8_session").api;

pub const limits = struct {
    /// Text bytes per packet; its hex plus the `O` stays well inside the
    /// packet size gdb was told.
    pub const chunk: usize = 512;
};

const digits = "0123456789abcdef";

/// Callback for streaming ITM `O` packets while a resume is still running.
pub const Sink = struct {
    context: *anyopaque,
    flushFn: *const fn (context: *anyopaque, session: *session_api.Session) void,

    pub fn flush(self: Sink, session: *session_api.Session) void {
        self.flushFn(self.context, session);
    }
};

/// Whether `request` resumes the target, the one time gdb takes `O`.
pub fn resumes(request: []const u8) bool {
    if (request.len == 0) return false;
    if (std.mem.startsWith(u8, request, "vCont;")) return true;
    return request[0] == 'c' or request[0] == 's';
}

/// Flush ITM port 0 on every attached core of `session` as framed `O` packets.
/// Missing ITM ports are ignored rather than failing the connection; only
/// transport write errors are returned.
pub fn flushSession(writer: anytype, session: *session_api.Session, framed: []u8) !void {
    const cores = [_]session_api.Core{ .cpu0, .cpu1 };
    for (cores) |core| {
        if (!session.hasCore(core)) continue;
        const port = session.itmPort(core) catch continue;
        try send(writer, port, framed);
    }
}

/// Send port 0's text, and a note of any characters it dropped, as framed
/// `O` packets, then clear it. `framed` is scratch for each frame.
pub fn send(writer: anytype, port: *itm.Itm, framed: []u8) !void {
    try text(writer, port.output(), framed);
    if (port.dropped != 0) {
        var note: [48]u8 = undefined;
        const said = std.fmt.bufPrint(&note, "({d} characters dropped)\n", .{port.dropped}) catch &note;
        try text(writer, said, framed);
    }
    port.clear();
}

fn text(writer: anytype, bytes: []const u8, framed: []u8) !void {
    var payload: [1 + 2 * limits.chunk]u8 = undefined;
    payload[0] = 'O';
    var rest = bytes;
    while (rest.len > 0) {
        const take: usize = @min(rest.len, limits.chunk);
        for (rest[0..take], 0..) |byte, index| {
            payload[1 + 2 * index] = digits[byte >> 4];
            payload[2 + 2 * index] = digits[byte & 0xf];
        }
        try writer.writeAll(try packet.frame(framed, payload[0 .. 1 + 2 * take]));
        rest = rest[take..];
    }
}

fn enabled() itm.Itm {
    var unit = itm.Itm{};
    _ = unit.write(itm.offsets.tcr, itm.tcr_bits.itmena, 4);
    _ = unit.write(itm.offsets.ter, 1, 4);
    return unit;
}

fn say(unit: *itm.Itm, msg: []const u8) void {
    for (msg) |byte| {
        _ = unit.write(itm.offsets.stim0, byte, 1);
    }
}

fn framedAs(out: *std.Io.Writer, payload: []const u8) !void {
    var framed: [64]u8 = undefined;
    try out.writeAll(try packet.frame(&framed, payload));
}

test "only a resume takes O packets" {
    try std.testing.expect(resumes("c"));
    try std.testing.expect(resumes("s"));
    try std.testing.expect(resumes("vCont;c:1"));
    try std.testing.expect(!resumes("vCont?"));
    try std.testing.expect(!resumes("g"));
    try std.testing.expect(!resumes(""));
}

test "port 0 text goes out as hex in an O packet and is then forgotten" {
    var unit = enabled();
    say(&unit, "hi\n");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var framed: [4096]u8 = undefined;
    try send(&out.writer, &unit, &framed);
    var expected: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer expected.deinit();
    try framedAs(&expected.writer, "O68690a");
    try std.testing.expectEqualStrings(expected.written(), out.written());
    try std.testing.expectEqual(@as(usize, 0), unit.output().len);
    out.clearRetainingCapacity();
    try send(&out.writer, &unit, &framed);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "long text is split into chunk-sized packets" {
    var unit = enabled();
    var line: [limits.chunk + 3]u8 = undefined;
    @memset(&line, 'a');
    say(&unit, &line);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var framed: [4096]u8 = undefined;
    try send(&out.writer, &unit, &framed);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.written(), "$O"));
    var tail: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer tail.deinit();
    try framedAs(&tail.writer, "O616161");
    try std.testing.expect(std.mem.endsWith(u8, out.written(), tail.written()));
}

test "characters the ITM dropped are reported after the text" {
    var unit = enabled();
    var full: [itm.limits.capacity + 2]u8 = undefined;
    @memset(&full, 'x');
    say(&unit, &full);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var framed: [4096]u8 = undefined;
    try send(&out.writer, &unit, &framed);
    const packets = itm.limits.capacity / limits.chunk + 1;
    try std.testing.expectEqual(@as(usize, packets), std.mem.count(u8, out.written(), "$O"));
    const note = "(2 characters dropped)\n";
    var tail: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer tail.deinit();
    try framedAs(&tail.writer, "O" ++ std.fmt.bytesToHex(note.*, .lower));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), tail.written()));
    try std.testing.expectEqual(@as(usize, 0), unit.dropped);
}
