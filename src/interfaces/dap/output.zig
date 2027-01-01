//! Live ITM port 0 ('stdout') and SCI UART TX ('console') DAP output event streaming (RA8EMU-1706).
const std = @import("std");

const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const Stream = struct {
    sub_id: ?usize = null,

    pub fn attach(self: *Stream, live: *session.api.Session) void {
        if (self.sub_id != null) return;
        self.sub_id = live.subscribe() catch null;
    }

    pub fn detach(self: *Stream, live: ?*session.api.Session) void {
        const id = self.sub_id orelse return;
        self.sub_id = null;
        if (live) |s| s.unsubscribe(id);
    }

    /// Drain pending UART TX bytes ('console') and ITM port 0 bytes ('stdout') as DAP output events.
    pub fn flush(
        self: *Stream,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        seq: *u32,
        out: *std.Io.Writer,
    ) !void {
        try self.flushUart(allocator, live, seq, out);
        try flushItmCore(allocator, live, .cpu0, seq, out);
        if (live.hasCore(.cpu1)) try flushItmCore(allocator, live, .cpu1, seq, out);
    }

    fn flushUart(
        self: *Stream,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        seq: *u32,
        out: *std.Io.Writer,
    ) !void {
        const id = self.sub_id orelse return;
        var events: [64]session.api.Event = undefined;
        var text: [512]u8 = undefined;
        var used: usize = 0;
        var rounds: usize = 0;
        while (rounds < 16) : (rounds += 1) {
            const read = live.pollEvents(id, &events) orelse break;
            if (read.count == 0) break;
            for (events[0..read.count]) |ev| {
                if (ev.kind != .uart_byte) continue;
                if (used == text.len) {
                    try emitOutput(allocator, seq, out, "console", text[0..used]);
                    used = 0;
                }
                text[used] = ev.payload.uart.byte;
                used += 1;
            }
            if (read.count < events.len) break;
        }
        if (used > 0) try emitOutput(allocator, seq, out, "console", text[0..used]);
    }
};

fn flushItmCore(
    allocator: std.mem.Allocator,
    live: *session.api.Session,
    core: session.api.Core,
    seq: *u32,
    out: *std.Io.Writer,
) !void {
    const port = live.itmPort(core) catch return;
    const slice = port.text.constSlice();
    if (slice.len == 0 and port.dropped == 0) return;
    if (slice.len > 0) {
        try emitOutput(allocator, seq, out, "stdout", slice);
        port.text.len = 0;
    }
    if (port.dropped != 0) {
        var note_buf: [64]u8 = undefined;
        const note = std.fmt.bufPrint(&note_buf, "[itm: {d} chars dropped]\n", .{port.dropped}) catch "";
        port.dropped = 0;
        if (note.len > 0) try emitOutput(allocator, seq, out, "stdout", note);
    }
}

pub fn emitOutput(
    allocator: std.mem.Allocator,
    seq: *u32,
    out: *std.Io.Writer,
    category: []const u8,
    text: []const u8,
) !void {
    seq.* = try std.math.add(u32, seq.*, 1);
    try p.event(allocator, out, seq.*, "output", .{
        .category = category,
        .output = text,
    });
}

test "dap output streams UART bytes as console and ITM port 0 as stdout events (RA8EMU-1706)" {
    var machine: session.stop_machine.Machine = .{};
    var live: session.api.Session = .{ .live = .{ .core = undefined, .machine = &machine, .budget = 0 } };
    var stream: Stream = .{};
    stream.attach(&live);
    defer stream.detach(&live);

    for ("hi\n") |b| {
        live.publish(.{ .core = .cpu0, .virtual_ns = 1, .kind = .uart_byte, .payload = .{ .uart = .{ .channel = 8, .byte = b } } });
    }
    // Enable ITM TCR + TER port 0 and write "ok" to stimulus port 0.
    _ = machine.itm.write(0xE80, 1, 4);
    _ = machine.itm.write(0xE00, 1, 4);
    _ = machine.itm.write(0x000, 'o', 1);
    _ = machine.itm.write(0x000, 'k', 1);

    var seq: u32 = 0;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try stream.flush(std.testing.allocator, &live, &seq, &out.writer);

    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"event\":\"output\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"category\":\"console\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"output\":\"hi\\n\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"category\":\"stdout\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"output\":\"ok\"") != null);
}
