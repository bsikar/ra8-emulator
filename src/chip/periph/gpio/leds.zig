//! Profile-driven GPIO LED level and edge tracking (`max_leds = 8`).
const std = @import("std");

pub const max_leds: usize = 8;

pub const TrackedLed = struct {
    port: u8 = 0,
    pin: u4 = 0,
};

pub const Tracker = struct {
    items: [max_leds]TrackedLed = defaultItems(),
    count: usize = 3,
    levels: [max_leds]u1 = @splat(0),
    edges: [max_leds]u32 = @splat(0),

    fn defaultItems() [max_leds]TrackedLed {
        var out: [max_leds]TrackedLed = @splat(.{});
        out[0] = .{ .port = 6, .pin = 0 };
        out[1] = .{ .port = 3, .pin = 3 };
        out[2] = .{ .port = 10, .pin = 7 };
        return out;
    }

    pub fn configure(self: *Tracker, leds: []const TrackedLed) void {
        const n = @min(leds.len, max_leds);
        self.items = @splat(.{});
        @memcpy(self.items[0..n], leds[0..n]);
        self.count = n;
        self.resetState();
    }

    pub fn resetState(self: *Tracker) void {
        self.levels = @splat(0);
        self.edges = @splat(0);
    }

    pub fn updatePort(self: *Tracker, port: u32, before: u16, next: u16) void {
        for (self.items[0..self.count], 0..) |led, i| {
            if (led.port != port) continue;
            const bit = @as(u16, 1) << led.pin;
            const was: u1 = if ((before & bit) != 0) 1 else 0;
            const now: u1 = if ((next & bit) != 0) 1 else 0;
            if (was == now) continue;
            self.levels[i] = now;
            self.edges[i] += 1;
        }
    }

    pub fn level(self: *const Tracker, index: usize) u1 {
        if (index >= self.count) return 0;
        return self.levels[index];
    }

    pub fn edgeCount(self: *const Tracker, index: usize) u32 {
        if (index >= self.count) return 0;
        return self.edges[index];
    }

    pub fn quiet(self: *const Tracker) bool {
        for (self.edges[0..self.count]) |count| {
            if (count != 0) return false;
        }
        return true;
    }
};

test "Tracker defaults to EK-RA8D2 LEDs and reconfigures cleanly for FPB-RA8E1" {
    var t: Tracker = .{};
    try std.testing.expectEqual(@as(usize, 3), t.count);
    t.updatePort(6, 0, 1);
    try std.testing.expectEqual(@as(u1, 1), t.level(0));
    try std.testing.expectEqual(@as(u32, 1), t.edgeCount(0));

    t.configure(&.{ .{ .port = 4, .pin = 4 }, .{ .port = 4, .pin = 8 } });
    try std.testing.expectEqual(@as(usize, 2), t.count);
    try std.testing.expect(t.quiet());
    t.updatePort(4, 0, (1 << 4) | (1 << 8));
    try std.testing.expectEqual(@as(u1, 1), t.level(0));
    try std.testing.expectEqual(@as(u1, 1), t.level(1));
    try std.testing.expectEqual(@as(u32, 1), t.edgeCount(0));
    try std.testing.expectEqual(@as(u32, 1), t.edgeCount(1));
}
