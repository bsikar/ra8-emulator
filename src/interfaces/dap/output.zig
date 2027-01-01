//! DAP `output` events draining ITM port 0 and UART TX event streams.
const std = @import("std");

const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const Output = struct {
    sub_id: ?usize = null,

    pub fn attach(self: *Output, live: *session.api.Session) void {
        if (self.sub_id != null) return;
        self.sub_id = live.subscribe() catch null;
    }

    pub fn detach(self: *Output, live: ?*session.api.Session) void {
        const id = self.sub_id orelse return;
        self.sub_id = null;
        if (live) |s| s.unsubscribe(id);
    }

    /// Emit DAP `output` events for pending ITM port 0 text and UART TX bytes.
    pub fn flush(
        self: *Output,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        seq: *u32,
        out: *std.Io.Writer,
    ) !void {
        try flushItm(allocator, live, seq, out);
        try self.flushUart(allocator, live, seq, out);
    }

    fn flushItm(allocator: std.mem.Allocator, live: *session.api.Session, seq: *u32, out: *std.Io.Writer) !void {
        const cores = [_]session.api.Core{ .cpu0, .cpu1 };
        for (cores) |core| {
            if (!live.hasCore(core)) continue;
            const port = live.itmPort(core) catch continue;
            const text = port.output();
            if (text.len == 0) continue;
            try emitOutput(allocator, seq, "stdout", text, out);
            port.clear();
        }
    }

    fn flushUart(
        self: *Output,
        allocator: std.mem.Allocator,
        live: *session.api.Session,
        seq: *u32,
        out: *std.Io.Writer,
    ) !void {
        const id = self.sub_id orelse return;
        var events: [64]session.api.Event = undefined;
        var text: [128]u8 = undefined;
        var used: usize = 0;
        while (true) {
            const read = live.pollEvents(id, &events) orelse break;
            if (read.count == 0) break;
            for (events[0..read.count]) |ev| {
                if (ev.kind != .uart_byte) continue;
                if (used == text.len) {
                    try emitOutput(allocator, seq, "console", text[0..used], out);
                    used = 0;
                }
                text[used] = ev.payload.uart.byte;
                used += 1;
            }
            if (read.count < events.len) break;
        }
        if (used > 0) try emitOutput(allocator, seq, "console", text[0..used], out);
    }
};

fn emitOutput(
    allocator: std.mem.Allocator,
    seq: *u32,
    category: []const u8,
    text: []const u8,
    out: *std.Io.Writer,
) !void {
    seq.* = try std.math.add(u32, seq.*, 1);
    try p.event(allocator, out, seq.*, "output", .{ .category = category, .output = text });
}
