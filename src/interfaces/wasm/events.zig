//! Event subscription management and binary `Kind.event` frame emission for
//! `ra8_emulator.wasm` (RA8EMU-1446).
const std = @import("std");

const api = @import("ra8_session").api;
const Media = @import("media.zig").Media;
const proto = @import("proto.zig");
const stop_machine = @import("ra8_session").stop_machine;

const rpc = proto.rpc;
const batch_size = 32;

/// Appends framed `ra8_rpc` packets into a caller-provided linear output buffer.
pub const FrameWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn remaining(self: *const FrameWriter) []u8 {
        return self.buf[self.pos..];
    }

    pub fn written(self: *const FrameWriter) []const u8 {
        return self.buf[0..self.pos];
    }

    pub fn emitFrame(self: *FrameWriter, comptime T: type, kind: u16, value: T) !void {
        const out = try rpc.frame.encode(T, kind, value, self.remaining());
        self.pos += out.len;
    }

    pub fn emitEvent(self: *FrameWriter, comptime T: type, topic: proto.Topic, payload: T, scratch: []u8) !void {
        const encoded = try rpc.codec.encode(T, payload, scratch);
        const ev: proto.Env.Event = .{ .topic = @backingInt(topic), .payload = encoded };
        try self.emitFrame(proto.Env.Event, rpc.Kind.event, ev);
    }
};

const UartRun = struct {
    bytes: [batch_size]u8 = undefined,
    len: usize = 0,
    core: proto.Core = .cpu0,
    channel: u8 = 0,
    ns: u64 = 0,

    fn shouldFlush(self: *const UartRun, core: proto.Core, channel: u8) bool {
        if (self.len == 0) return false;
        return self.core != core or self.channel != channel or self.len == self.bytes.len;
    }

    fn push(self: *UartRun, core: proto.Core, channel: u8, ns: u64, byte: u8) void {
        self.core = core;
        self.channel = channel;
        self.ns = ns;
        self.bytes[self.len] = byte;
        self.len += 1;
    }

    fn flush(self: *UartRun, feeds: *Feeds, writer: *FrameWriter, scratch: []u8) void {
        if (self.len == 0) return;
        const msg: proto.Uart = .{
            .core = self.core,
            .channel = self.channel,
            .virtual_ns = self.ns,
            .bytes = self.bytes[0..self.len],
        };
        writer.emitEvent(proto.Uart, .uart, msg, scratch) catch {
            feeds.dropped_events +%= 1;
        };
        self.len = 0;
    }
};

const LcdPending = struct {
    saw: [2]bool = .{ false, false },
    ns: [2]u64 = .{ 0, 0 },

    fn any(self: *const LcdPending) bool {
        return self.saw[0] or self.saw[1];
    }
};

pub const Feeds = struct {
    topics: [2]u8 = .{ 0, 0 },
    pending_stop: ?proto.Stopped = null,
    uart_feed: ?usize = null,
    lcd_feed: ?usize = null,
    session_feed: ?usize = null,
    dropped_events: u32 = 0,

    pub fn clear(self: *Feeds, maybe_session: ?*api.Session) void {
        if (maybe_session) |session| {
            release(session, &self.uart_feed);
            if (self.lcd_feed != null) {
                release(session, &self.lcd_feed);
                if (session.display) |display| display.watch(false);
            }
            release(session, &self.session_feed);
        }
        self.topics = .{ 0, 0 };
        self.pending_stop = null;
        self.uart_feed = null;
        self.lcd_feed = null;
        self.session_feed = null;
        self.dropped_events = 0;
    }

    pub fn wants(self: *const Feeds, core: proto.Core, topic: proto.Topic) bool {
        const bit = topicBit(topic) orelse return false;
        return (self.topics[@backingInt(core)] & bit) != 0;
    }

    pub fn subscribe(self: *Feeds, maybe_session: ?*api.Session, args: proto.Subscription) !void {
        const bit = topicBit(args.topic) orelse return error.BadTopic;
        if (maybe_session) |session| try self.bindTopic(session, args.topic);
        self.topics[@backingInt(args.core)] |= bit;
    }

    pub fn unsubscribe(self: *Feeds, maybe_session: ?*api.Session, args: proto.Subscription) !void {
        const bit = topicBit(args.topic) orelse return error.BadTopic;
        self.topics[@backingInt(args.core)] &= ~bit;
        if (maybe_session) |session| self.maybeReleaseTopic(session, args.topic);
    }

    pub fn bindAll(self: *Feeds, session: *api.Session) !void {
        if ((self.topics[0] | self.topics[1]) == 0) return;
        inline for (.{ proto.Topic.uart, proto.Topic.lcd_dirty, proto.Topic.session }) |topic| {
            const bit = topicBit(topic).?;
            if (((self.topics[0] | self.topics[1]) & bit) != 0) {
                try self.bindTopic(session, topic);
            }
        }
    }

    pub fn pump(
        self: *Feeds,
        session: *api.Session,
        media: *Media,
        allocator: std.mem.Allocator,
        writer: *FrameWriter,
        scratch: []u8,
    ) void {
        self.pumpUart(session, writer, scratch);
        self.pumpLcd(session, media, allocator, writer, scratch);
        self.pumpSession(session, writer, scratch);
        if (self.pending_stop) |stop| {
            self.pending_stop = null;
            if (self.wants(stop.core, .stop)) {
                writer.emitEvent(proto.Stopped, .stop, stop, scratch) catch {
                    self.dropped_events +%= 1;
                };
            }
        }
    }

    fn bindTopic(self: *Feeds, session: *api.Session, topic: proto.Topic) !void {
        switch (topic) {
            .uart => if (self.uart_feed == null) {
                self.uart_feed = try session.subscribe();
            },
            .lcd_dirty => if (self.lcd_feed == null) {
                self.lcd_feed = try session.subscribe();
                if (session.display) |display| display.watch(true);
            },
            .session => if (self.session_feed == null) {
                self.session_feed = try session.subscribe();
            },
            else => {},
        }
    }

    fn maybeReleaseTopic(self: *Feeds, session: *api.Session, topic: proto.Topic) void {
        const bit = topicBit(topic) orelse return;
        if (((self.topics[0] | self.topics[1]) & bit) != 0) return;
        switch (topic) {
            .uart => release(session, &self.uart_feed),
            .lcd_dirty => if (self.lcd_feed != null) {
                release(session, &self.lcd_feed);
                if (session.display) |display| display.watch(false);
            },
            .session => release(session, &self.session_feed),
            else => {},
        }
    }

    fn pumpUart(self: *Feeds, session: *api.Session, writer: *FrameWriter, scratch: []u8) void {
        const id = self.uart_feed orelse return;
        var batch: [batch_size]api.Event = undefined;
        while (session.pollEvents(id, &batch)) |read| {
            self.drainUartBatch(batch[0..read.count], writer, scratch);
            if (read.count < batch_size) break;
        }
    }

    fn drainUartBatch(self: *Feeds, items: []const api.Event, writer: *FrameWriter, scratch: []u8) void {
        var run: UartRun = .{};
        for (items) |ev| {
            if (ev.kind != .uart_byte) continue;
            const c: proto.Core = @fromBackingInt(@backingInt(ev.core));
            if (!self.wants(c, .uart)) continue;
            const u = ev.payload.uart;
            if (run.shouldFlush(c, u.channel)) run.flush(self, writer, scratch);
            run.push(c, u.channel, ev.virtual_ns, u.byte);
        }
        run.flush(self, writer, scratch);
    }

    fn pumpLcd(
        self: *Feeds,
        session: *api.Session,
        media: *Media,
        allocator: std.mem.Allocator,
        writer: *FrameWriter,
        scratch: []u8,
    ) void {
        const id = self.lcd_feed orelse return;
        const pending = self.collectLcdPending(session, id);
        if (!pending.any()) return;
        self.emitLcdPending(session, media, allocator, pending, writer, scratch);
    }

    fn collectLcdPending(self: *Feeds, session: *api.Session, id: usize) LcdPending {
        var pending: LcdPending = .{};
        var batch: [batch_size]api.Event = undefined;
        while (session.pollEvents(id, &batch)) |read| {
            self.recordLcdBatch(batch[0..read.count], &pending);
            if (read.count < batch_size) break;
        }
        return pending;
    }

    fn recordLcdBatch(self: *const Feeds, items: []const api.Event, pending: *LcdPending) void {
        for (items) |ev| {
            if (ev.kind != .lcd_frame and ev.kind != .rewound) continue;
            const idx = @backingInt(ev.core);
            const core: proto.Core = @fromBackingInt(@as(u8, @intCast(idx)));
            if (self.wants(core, .lcd_dirty)) {
                pending.saw[idx] = true;
                pending.ns[idx] = ev.virtual_ns;
            }
        }
    }

    fn emitLcdPending(
        self: *Feeds,
        session: *api.Session,
        media: *Media,
        allocator: std.mem.Allocator,
        pending: LcdPending,
        writer: *FrameWriter,
        scratch: []u8,
    ) void {
        var frame = session.frame(allocator) catch return;
        defer frame.deinit(allocator);
        if (frame.width == 0 or frame.height == 0) return;
        const w16: u16 = @intCast(@min(frame.width, std.math.maxInt(u16)));
        const h16: u16 = @intCast(@min(frame.height, std.math.maxInt(u16)));
        media.writeGrayscale(frame.width, frame.height, frame.pixels, 0, 0, w16, h16) catch {
            self.dropped_events +%= 1;
            return;
        };
        for (pending.saw, 0..) |due, idx| {
            if (!due) continue;
            const core: proto.Core = @fromBackingInt(@as(u8, @intCast(idx)));
            emitDirtyStrips(writer, core, w16, h16, pending.ns[idx], frame.pixels, scratch, &self.dropped_events);
        }
    }

    fn pumpSession(self: *Feeds, session: *api.Session, writer: *FrameWriter, scratch: []u8) void {
        const id = self.session_feed orelse return;
        var batch: [batch_size]api.Event = undefined;
        while (session.pollEvents(id, &batch)) |read| {
            self.drainSessionBatch(batch[0..read.count], writer, scratch);
            if (read.count < batch_size) break;
        }
    }

    fn drainSessionBatch(self: *Feeds, items: []const api.Event, writer: *FrameWriter, scratch: []u8) void {
        for (items) |ev| {
            const kind = sessionEventKind(ev.kind) orelse continue;
            const c: proto.Core = @fromBackingInt(@backingInt(ev.core));
            if (!self.wants(c, .session)) continue;
            const msg: proto.SessionEvent = .{ .core = c, .kind = kind, .address = ev.address orelse 0 };
            writer.emitEvent(proto.SessionEvent, .session, msg, scratch) catch {
                self.dropped_events +%= 1;
            };
        }
    }
};

pub fn stoppedOf(session: *api.Session, of: proto.Core, ended: api.Ended) proto.Stopped {
    const which: api.Core = @fromBackingInt(@backingInt(of));
    const pc = session.register(which, .pc) catch 0;
    return switch (ended) {
        .count => .{ .core = of, .reason = .count, .address = pc, .detail = 0 },
        .core => |stop| .{
            .core = of,
            .reason = .core_fault,
            .address = pc,
            .detail = @backingInt(std.meta.activeTag(stop)),
        },
        .stop => |stop| .{ .core = of, .reason = stopReason(stop), .address = pc, .detail = stopDetail(stop) },
    };
}

fn emitDirtyStrips(
    writer: *FrameWriter,
    core: proto.Core,
    width: u16,
    height: u16,
    ns: u64,
    pixels: []const u8,
    scratch: []u8,
    dropped: *u32,
) void {
    if (width == 0 or height == 0) return;
    const w_usize: usize = width;
    const rows_per_chunk = @max(@as(usize, 1), proto.max_dirty_pixels / w_usize);
    var y: usize = 0;
    while (y < height) {
        const rows = @min(rows_per_chunk, @as(usize, height) - y);
        const start = std.math.mul(usize, y, w_usize) catch break;
        const span = std.math.mul(usize, rows, w_usize) catch break;
        const end = std.math.add(usize, start, span) catch break;
        if (end > pixels.len) break;
        const rect: proto.DirtyRect = .{
            .core = core,
            .x = 0,
            .y = @intCast(y),
            .width = width,
            .height = @intCast(rows),
            .virtual_ns = ns,
            .pixels = pixels[start..end],
        };
        writer.emitEvent(proto.DirtyRect, .lcd_dirty, rect, scratch) catch {
            dropped.* +%= 1;
            return;
        };
        y += rows;
    }
}

fn stopReason(stop: stop_machine.Stop) proto.StopReason {
    return std.meta.stringToEnum(proto.StopReason, @tagName(stop)) orelse .halt_requested;
}

fn stopDetail(stop: stop_machine.Stop) u32 {
    return switch (stop) {
        .watchpoint => |hit| hit.id,
        .replay_failed => |failure| @backingInt(failure.source),
        inline else => |value| if (@typeInfo(@TypeOf(value)) == .int) @truncate(value) else 0,
    };
}

fn sessionEventKind(kind: api.Event.Kind) ?proto.EventKind {
    return std.meta.stringToEnum(proto.EventKind, @tagName(kind));
}

fn topicBit(topic: proto.Topic) ?u8 {
    return switch (topic) {
        .stop => 1 << 0,
        .uart => 1 << 1,
        .speed => 1 << 2,
        .lcd_dirty => 1 << 3,
        .trace => 1 << 4,
        .session => 1 << 5,
        .transport => 1 << 6,
    };
}

fn release(session: *api.Session, feed: *?usize) void {
    const id = feed.* orelse return;
    session.unsubscribe(id);
    feed.* = null;
}

test "FrameWriter encodes contiguous ra8_rpc event frames" {
    var out_buf: [256]u8 = undefined;
    var scratch: [128]u8 = undefined;
    var writer: FrameWriter = .{ .buf = &out_buf };
    const stop: proto.Stopped = .{ .core = .cpu0, .reason = .breakpoint, .address = 0x2000_0100, .detail = 7 };
    try writer.emitEvent(proto.Stopped, .stop, stop, &scratch);

    const frame = try rpc.frame.split(writer.written(), proto.max_body);
    try std.testing.expectEqual(rpc.Kind.event, frame.kind);
    const ev = try rpc.codec.decode(proto.Env.Event, frame.payload);
    try std.testing.expectEqual(@backingInt(proto.Topic.stop), ev.topic);
    const decoded = try rpc.codec.decode(proto.Stopped, ev.payload);
    try std.testing.expectEqual(stop, decoded);
}

test "emitDirtyStrips handles short pixel buffers without out-of-bounds slicing" {
    var out_buf: [256]u8 = undefined;
    var scratch: [256]u8 = undefined;
    var writer: FrameWriter = .{ .buf = &out_buf };
    var dropped: u32 = 0;
    const short_pixels = [_]u8{ 1, 2, 3 };
    emitDirtyStrips(&writer, .cpu0, 65535, 65535, 0, &short_pixels, &scratch, &dropped);
    try std.testing.expectEqual(@as(usize, 0), writer.written().len);
    try std.testing.expectEqual(@as(u32, 0), dropped);
}
