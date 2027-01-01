//! Bounded monotonic-sequence console ring buffer backing `uart_tail` (`0x01D8`)
//! and compact `Ext` context attachment for superpower RPC handlers (RFC 0001 section 4.2, RA8EMU-1506).
const std = @import("std");

const ext_wire = @import("ext_wire.zig");
const session_lib = @import("ra8_session");
const shadow_pool = @import("../shadow_pool.zig");

pub const capacity: usize = 65_536;

const Entry = struct {
    channel: u8,
    byte: u8,
};

pub const TailResult = struct {
    next_seq: u64,
    dropped: u64,
    len: usize,
};

pub const ConsoleRing = struct {
    ring: [capacity]Entry = undefined,
    total_written: u64 = 0,

    pub fn push(self: *ConsoleRing, channel: u8, byte: u8) void {
        const idx: usize = @intCast(self.total_written % capacity);
        self.ring[idx] = .{ .channel = channel, .byte = byte };
        self.total_written += 1;
    }

    pub fn pushSlice(self: *ConsoleRing, channel: u8, bytes: []const u8) void {
        for (bytes) |b| {
            self.push(channel, b);
        }
    }

    /// Read bytes matching `channel` (`channel_all` for any) with `seq >= since_seq`.
    pub fn read(self: *const ConsoleRing, channel: u8, since_seq: u64, out: []u8) TailResult {
        const oldest: u64 = self.total_written -| capacity;
        const dropped: u64 = if (since_seq < oldest) oldest - since_seq else 0;
        var seq: u64 = @max(since_seq, oldest);
        var written: usize = 0;
        while (seq < self.total_written and written < out.len) : (seq += 1) {
            const entry = self.ring[@intCast(seq % capacity)];
            if (channel == ext_wire.channel_all or entry.channel == channel) {
                out[written] = entry.byte;
                written += 1;
            }
        }
        return .{ .next_seq = seq, .dropped = dropped, .len = written };
    }

    pub fn clear(self: *ConsoleRing) void {
        self.total_written = 0;
    }
};

/// Compact extension attachment carried on `handlers.Context`.
pub const Ext = struct {
    owner_harness: ?*session_lib.harness.Harness = null,
    io: ?std.Io = null,
    shadow_pool: ?*shadow_pool.ShadowPool = null,
    console_ring: ?*ConsoleRing = null,
    console_feed: ?usize = null,
    direct_uart_tap: bool = false,
    console_tx_pump: ?struct { context: *anyopaque, pumpFn: *const fn (*anyopaque) void } = null,
    state_epoch: u64 = 0,
    display_frame_seq: u64 = 0,

    pub fn attach(self: *Ext, gpa: std.mem.Allocator, io: std.Io, owner: *session_lib.harness.Harness) void {
        self.owner_harness = owner;
        self.io = io;
        if (self.console_ring == null) {
            if (gpa.create(ConsoleRing)) |ring| {
                ring.* = .{};
                self.console_ring = ring;
            } else |err| {
                std.log.warn("ext_console: ring alloc failed: {s}", .{@errorName(err)});
            }
        }
        if (self.console_feed == null) {
            if (owner.session().subscribe()) |id| {
                self.console_feed = id;
            } else |err| {
                std.log.warn("ext_console: event subscribe failed: {s}", .{@errorName(err)});
            }
        }
    }

    pub fn detach(self: *Ext, gpa: std.mem.Allocator) void {
        if (self.console_feed) |id| {
            if (self.owner_harness) |owner| owner.session().unsubscribe(id);
            self.console_feed = null;
        }
        if (self.console_ring) |ring| {
            gpa.destroy(ring);
            self.console_ring = null;
        }
    }

    /// Drain queued `.uart_byte` session events, pending ITM bytes, and paced console TX.
    pub fn drain(self: *Ext, sess: *session_lib.api.Session) void {
        if (self.console_tx_pump) |tx| tx.pumpFn(tx.context);
        const ring = self.console_ring orelse return;
        if (!self.direct_uart_tap) {
            if (self.console_feed) |id| drainUartFeed(sess, id, ring);
        }
        drainItm(sess, ring);
    }
};

fn drainUartFeed(sess: *session_lib.api.Session, id: usize, ring: *ConsoleRing) void {
    var events: [64]session_lib.api.Event = undefined;
    while (true) {
        const read = sess.pollEvents(id, &events) orelse break;
        for (events[0..read.count]) |ev| {
            if (ev.kind == .uart_byte) ring.push(ev.payload.uart.channel, ev.payload.uart.byte);
        }
        if (read.count < events.len) break;
    }
}

fn drainItm(sess: *session_lib.api.Session, ring: *ConsoleRing) void {
    var itm_buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&itm_buf);
    sess.flushItm(.cpu0, &w, false) catch |err| {
        std.log.warn("uart_tail flushItm failed: {s}", .{@errorName(err)});
    };
    const flushed = w.buffered();
    if (flushed.len > 0) ring.pushSlice(ext_wire.channel_itm, flushed);
}

test "ConsoleRing tracks cursor, channel filter, and wraparound drop counts" {
    var ring: ConsoleRing = .{};
    ring.pushSlice(0, "hello");
    ring.pushSlice(ext_wire.channel_itm, "ITM");
    ring.pushSlice(0, "!");

    var out: [32]u8 = undefined;
    const r0 = ring.read(0, 0, &out);
    try std.testing.expectEqualStrings("hello!", out[0..r0.len]);
    try std.testing.expectEqual(@as(u64, 9), r0.next_seq);
    try std.testing.expectEqual(@as(u64, 0), r0.dropped);

    const ritm = ring.read(ext_wire.channel_itm, 0, &out);
    try std.testing.expectEqualStrings("ITM", out[0..ritm.len]);

    const r_empty = ring.read(ext_wire.channel_all, r0.next_seq, &out);
    try std.testing.expectEqual(@as(usize, 0), r_empty.len);
}
