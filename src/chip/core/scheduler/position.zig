//! Ordered gaps in a saved two-core round.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const Phase = enum(u8) { cpu0, cpu1, board };
pub const Gap = enum(u8) { retired, polled };
pub const Position = struct {
    branch: u32 = 0,
    r: u64 = 0,
    phase: Phase = .cpu0,
    o: u32 = 0,
    gap: Gap = .retired,

    /// Branches are separate lines, so their positions are incomparable.
    pub fn order(a: Position, b: Position) ?std.math.Order {
        if (a.branch != b.branch) return null;
        inline for (.{ "r", "phase", "o", "gap" }) |name| {
            const left = @field(a, name);
            const right = @field(b, name);
            const result = if (@typeInfo(@TypeOf(left)) == .@"enum")
                std.math.order(@backingInt(left), @backingInt(right))
            else
                std.math.order(left, right);
            if (result != .eq) return result;
        }
        return .eq;
    }

    pub fn slots(self: Position, core: u1, base: [2]u64, lengths: [2]u32) u64 {
        const phase = @backingInt(self.phase);
        return base[core] +| if (phase < core) @as(u64, 0) else if (phase == core) self.o else lengths[core];
    }
};

const test_Position = chip_root.core.scheduler.Position;

test "grid strict Position mapping distinguishes both core phases and atomic board gaps" {
    const base: [2]u64 = .{ 300, 170 };
    const lengths: [2]u32 = .{ 16, 8 };
    const cpu0: test_Position = .{ .r = 7, .o = 15, .gap = .polled };
    const cpu1: test_Position = .{ .r = 7, .phase = .cpu1, .o = 3, .gap = .retired };
    const board: test_Position = .{ .r = 7, .phase = .board, .o = 1 };
    try std.testing.expectEqual(@as(u64, 315), cpu0.slots(0, base, lengths));
    try std.testing.expectEqual(@as(u64, 170), cpu0.slots(1, base, lengths));
    try std.testing.expectEqual(@as(u64, 316), cpu1.slots(0, base, lengths));
    try std.testing.expectEqual(@as(u64, 173), cpu1.slots(1, base, lengths));
    try std.testing.expectEqual(@as(u64, 178), board.slots(1, base, lengths));
    try std.testing.expectEqual(@as(?std.math.Order, .lt), test_Position.order(cpu0, cpu1));
    try std.testing.expectEqual(@as(?std.math.Order, .gt), test_Position.order(cpu1, cpu0));
    try std.testing.expectEqual(@as(?std.math.Order, .eq), test_Position.order(cpu0, cpu0));
    try std.testing.expectEqual(@as(?std.math.Order, .lt), test_Position.order(cpu1, board));
    try std.testing.expectEqual(@as(?std.math.Order, .lt), test_Position.order(.{ .r = 7, .o = 15, .gap = .retired }, cpu0));
    try std.testing.expectEqual(@as(?std.math.Order, null), test_Position.order(cpu0, .{ .branch = 1 }));
    try std.testing.expectEqual(std.math.maxInt(u64), cpu0.slots(0, .{ std.math.maxInt(u64) - 2, 0 }, lengths));
}
