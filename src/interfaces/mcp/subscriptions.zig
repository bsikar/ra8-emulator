//! Rate-capped, bounded-memory `ra8://` resource subscription manager.
//!
//! Enforces RFC 0001 section 5.2:
//! - Hard rate cap `<= 2 Hz` (`>= 500 ms` min interval) for `lcd_dirty` with
//!   debounced coalescing so display bursts never flood turn-based AI clients.
//! - Bounded per-subscriber ring buffer (`max_events = 256`, `max_bytes = 512 KiB`)
//!   dropping oldest entries on overflow.
const proto = @import("ra8_rpc").session.rpc;
const std = @import("std");

pub const max_ring_events: usize = 256;
pub const max_ring_bytes: usize = 512 * 1024;
pub const lcd_min_interval_ns: i96 = 500 * std.time.ns_per_ms;

pub const Event = struct {
    topic: proto.Topic,
    uri: []u8,
    payload: []u8,
    timestamp_ns: i96,
};

pub const SubscriptionManager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    ring: std.ArrayList(Event) = .empty,
    ring_bytes: usize = 0,
    dropped_count: u64 = 0,
    coalesced_lcd_count: u64 = 0,
    last_lcd_emit_ns: ?i96 = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) SubscriptionManager {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(self: *SubscriptionManager) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.ring.items) |ev| {
            self.gpa.free(ev.uri);
            self.gpa.free(ev.payload);
        }
        self.ring.deinit(self.gpa);
        self.ring_bytes = 0;
    }

    /// Maps an RPC `proto.Topic` to its canonical `ra8://` resource URI.
    pub fn topicToUri(topic: proto.Topic) []const u8 {
        return switch (topic) {
            .stop, .session, .speed, .transport => "ra8://session/status",
            .uart => "ra8://console/uart/0",
            .lcd_dirty => "ra8://display/frame.png",
            .trace => "ra8://session/timeline",
        };
    }

    /// Records a topic event with 2 Hz `lcd_dirty` coalescing and 256-event / 512 KiB caps.
    /// Returns true if the event was admitted (not rate-coalesced).
    pub fn pushAt(self: *SubscriptionManager, topic: proto.Topic, payload: []const u8, now_ns: i96) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (topic == .lcd_dirty) {
            if (self.last_lcd_emit_ns) |last| {
                if (now_ns - last < lcd_min_interval_ns) {
                    self.coalesced_lcd_count += 1;
                    return false;
                }
            }
            self.last_lcd_emit_ns = now_ns;
        }

        const uri = topicToUri(topic);
        const cap_payload = payload[0..@min(payload.len, max_ring_bytes / 2)];
        const entry_bytes = uri.len + cap_payload.len;

        while (self.ring.items.len >= max_ring_events or
            (self.ring.items.len > 0 and self.ring_bytes + entry_bytes > max_ring_bytes))
        {
            const old = self.ring.orderedRemove(0);
            self.ring_bytes -= old.uri.len + old.payload.len;
            self.gpa.free(old.uri);
            self.gpa.free(old.payload);
            self.dropped_count += 1;
        }

        const owned_uri = try self.gpa.dupe(u8, uri);
        errdefer self.gpa.free(owned_uri);
        const owned_payload = try self.gpa.dupe(u8, cap_payload);
        errdefer self.gpa.free(owned_payload);

        try self.ring.append(self.gpa, .{
            .topic = topic,
            .uri = owned_uri,
            .payload = owned_payload,
            .timestamp_ns = now_ns,
        });
        self.ring_bytes += entry_bytes;
        return true;
    }

    pub fn push(self: *SubscriptionManager, topic: proto.Topic, payload: []const u8) !bool {
        const now_ns = std.Io.Timestamp.now(self.io, .awake).nanoseconds;
        return self.pushAt(topic, payload, now_ns);
    }

    pub fn pop(self: *SubscriptionManager) ?Event {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.ring.items.len == 0) return null;
        const ev = self.ring.orderedRemove(0);
        self.ring_bytes -= ev.uri.len + ev.payload.len;
        return ev;
    }

    pub fn freeEvent(self: *const SubscriptionManager, ev: Event) void {
        self.gpa.free(ev.uri);
        self.gpa.free(ev.payload);
    }

    pub fn len(self: *SubscriptionManager) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.ring.items.len;
    }
};

test "lcd_dirty rate-capped at 2 Hz and ring bounded to 256 events / 512 KiB" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var mgr = SubscriptionManager.init(gpa, io);
    defer mgr.deinit();

    // First lcd_dirty passes; 2nd at +100ms is coalesced; 3rd at +500ms passes.
    try std.testing.expect(try mgr.pushAt(.lcd_dirty, "f0", 1_000_000_000));
    try std.testing.expect(!try mgr.pushAt(.lcd_dirty, "f1", 1_100_000_000));
    try std.testing.expect(try mgr.pushAt(.lcd_dirty, "f2", 1_500_000_000));
    try std.testing.expectEqual(@as(u64, 1), mgr.coalesced_lcd_count);

    // Push 300 uart events -> ring capped at 256 with oldest dropped.
    for (0..300) |i| {
        _ = try mgr.pushAt(.uart, "hi", @intCast((i + 10) * 1_000_000));
    }
    try std.testing.expectEqual(max_ring_events, mgr.len());
    try std.testing.expect(mgr.dropped_count >= 46);
    try std.testing.expect(mgr.ring_bytes <= max_ring_bytes);
}
