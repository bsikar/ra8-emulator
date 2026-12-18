//! Himax development kit wiring.
const std = @import("std");

pub const grove_vision_ai_v2 = @import("grove_vision_ai_v2.zig");

test {
    std.testing.refAllDecls(@This());
}

test "Himax board namespace exposes Grove Vision AI V2 timer frequency" {
    try std.testing.expectEqual(@as(u64, 24_000_000), grove_vision_ai_v2.timer_hz);
}
