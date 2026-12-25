//! Host input polled at board boundaries and queued on the console SCI.
const ByteSource = @import("../byte_source.zig").ByteSource;
const sci = @import("sci.zig");
const sci_reply = @import("reply.zig");

pub const Hook = struct {
    context: *anyopaque,
    feedFn: *const fn (context: *anyopaque, bytes: []const u8) void,
    /// True while the host must not be heard: a replay's keystrokes come
    /// from its history. Null never holds.
    heldFn: ?*const fn (context: *anyopaque) bool = null,
};

pub const Input = struct {
    /// `--console`: the host stream typed into SCI8, filled by the
    /// application (the CLI's own stdin). Null means no console input.
    source: ?ByteSource = null,
    /// `--console-reply`: typed after its prompt, with or without stdin.
    reply: sci_reply.Reply = .{},
    /// Choke point routing for console keystrokes (RA8EMU-1196, slice 20).
    hook: ?Hook = null,

    /// Move bytes waiting on the host stream into SCI8's RX ring.
    /// The read never waits, which keeps the run loop in control of progress.
    pub fn poll(self: *Input, unit: *sci.Sci) void {
        self.pollWith(unit, sendBytes);
    }

    /// Move bytes waiting on the host stream into any receiver exposing `pushRx`.
    pub fn pollPush(self: *Input, receiver: anytype) void {
        self.pollWith(receiver, pushBytes);
    }

    fn pollWith(self: *Input, context: anytype, comptime writeFn: anytype) void {
        if (self.skipHeldReply()) return;
        if (self.takeReply()) |text| {
            writeFn(self, context, text);
            writeFn(self, context, "\n");
        }
        const source = self.source orelse return;
        var bytes: [256]u8 = undefined;
        const count = source.read(&bytes) orelse return;
        if (count == 0) {
            self.source = null;
            return;
        }
        writeFn(self, context, bytes[0..count]);
    }

    fn skipHeldReply(self: *Input) bool {
        const h = self.hook orelse return false;
        const held = h.heldFn orelse return false;
        if (!held(h.context)) return false;
        if (self.reply.due) {
            self.reply.due = false;
            self.reply.sent = true;
        }
        return true;
    }

    fn takeReply(self: *Input) ?[]const u8 {
        if (!self.reply.due) return null;
        self.reply.due = false;
        self.reply.sent = true;
        return self.reply.text;
    }

    fn sendBytes(self: *Input, unit: *sci.Sci, bytes: []const u8) void {
        if (self.hook) |h| {
            h.feedFn(h.context, bytes);
            return;
        }
        unit.feedConsole(bytes);
    }

    fn pushBytes(_: *Input, receiver: anytype, bytes: []const u8) void {
        for (bytes) |ch| {
            receiver.pushRx(ch);
        }
    }
};

test "sci input pollPush emits due reply with newline and clears source on EOF" {
    var src: TestSource = .{ .chunks = &.{ "hi", "" } };
    var rx: TestRx = .{};
    var inp: Input = .{
        .source = src.source(),
        .reply = .{ .prompt = ">", .text = "ok", .due = true },
    };
    inp.pollPush(&rx);
    try std.testing.expect(inp.reply.sent);
    try std.testing.expect(!inp.reply.due);
    try std.testing.expectEqualStrings("ok\nhi", rx.slice());
    inp.pollPush(&rx);
    try std.testing.expectEqual(@as(?ByteSource, null), inp.source);
}

test "sci input hook routes bytes and heldFn suppresses replay input while marking reply sent" {
    var unit = sci.Sci.init();
    var hlog: TestHook = .{ .held = true };
    var inp: Input = .{
        .reply = .{ .prompt = ">", .text = "skip", .due = true },
        .hook = hlog.hook(),
    };
    inp.poll(&unit);
    try std.testing.expect(inp.reply.sent);
    try std.testing.expect(!inp.reply.due);
    try std.testing.expectEqual(@as(usize, 0), hlog.len);
    hlog.held = false;
    inp.reply = .{ .prompt = ">", .text = "go", .due = true };
    inp.poll(&unit);
    try std.testing.expectEqualStrings("go\n", hlog.buf[0..hlog.len]);
}

const std = @import("std");

const TestRx = struct {
    buf: [32]u8 = undefined,
    len: usize = 0,

    pub fn pushRx(self: *TestRx, ch: u8) void {
        self.buf[self.len] = ch;
        self.len += 1;
    }

    fn slice(self: *const TestRx) []const u8 {
        return self.buf[0..self.len];
    }
};

const TestSource = struct {
    chunks: []const []const u8,
    idx: usize = 0,

    fn source(self: *TestSource) ByteSource {
        return .{ .context = @intFromPtr(self), .readFn = readFn };
    }

    fn readFn(ctx: usize, into: []u8) ?usize {
        const self: *TestSource = @ptrFromInt(ctx);
        if (self.idx >= self.chunks.len) return null;
        const c = self.chunks[self.idx];
        self.idx += 1;
        @memcpy(into[0..c.len], c);
        return c.len;
    }
};

const TestHook = struct {
    held: bool = false,
    buf: [32]u8 = undefined,
    len: usize = 0,

    fn hook(self: *TestHook) Hook {
        return .{ .context = self, .feedFn = feedFn, .heldFn = heldFn };
    }

    fn feedFn(ctx: *anyopaque, bytes: []const u8) void {
        const self: *TestHook = @ptrCast(@alignCast(ctx));
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    fn heldFn(ctx: *anyopaque) bool {
        const self: *TestHook = @ptrCast(@alignCast(ctx));
        return self.held;
    }
};
