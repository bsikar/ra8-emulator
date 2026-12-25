//! A frozen board-time interval. Sleep consumes time without consuming slots.
const std = @import("std");

pub const Stretch = struct {
    carry: u32 = 0,
    full: u32 = 0,
    dirty: bool = false,

    pub fn open(self: *Stretch, size: u32) void {
        if (self.full != 0) return;
        self.full = @max(size, 1);
    }

    pub fn left(self: Stretch) u32 {
        return self.full -| self.carry;
    }

    pub fn nowAfter(self: Stretch, closed: u64) u64 {
        return closed +| self.carry;
    }
};

/// Root parameters and board edges alone select the next interval.
pub fn width(normal: u32, edges: []const u64, extend: bool) u32 {
    var nearest: u64 = 0;
    for (edges) |edge| {
        if (edge != 0 and (nearest == 0 or edge < nearest)) nearest = edge;
    }
    const base = @max(normal, 1);
    if (nearest == 0 or (!extend and nearest >= base)) return base;
    return @intCast(@min(nearest, 0xffffffff));
}

const stretch = @This();

test "grid strict Stretch stays frozen and time projection includes uncharged sleep" {
    var saved: stretch.Stretch = .{};
    saved.open(stretch.width(100, &.{ 90, 300, 0 }, false));
    saved.carry = 17;
    saved.open(200);
    try std.testing.expectEqual(@as(u32, 90), saved.full);
    try std.testing.expectEqual(@as(u32, 73), saved.left());
    try std.testing.expectEqual(@as(u64, 1017), saved.nowAfter(1000));
    try std.testing.expectEqual(@as(u32, 300), stretch.width(100, &.{ 0, 300, 900 }, true));
    try std.testing.expectEqual(@as(u32, 100), stretch.width(100, &.{ 300, 900 }, false));
}

test "Stretch.left saturates to zero when carry exceeds full" {
    const s: stretch.Stretch = .{ .full = 10, .carry = 25 };
    try std.testing.expectEqual(@as(u32, 0), s.left());
}
