//! Vendor board wiring profiles outside shared RA8 board wiring (ADR 0004).
const std = @import("std");

pub const himax = @import("vendor/himax/himax.zig");
pub const renesas = @import("vendor/renesas/renesas.zig");

test {
    std.testing.refAllDecls(@This());
}

test "vendor board namespace exports Renesas and Himax board wiring" {
    try std.testing.expect(@TypeOf(renesas.fpb_ra8e1.attach) != void);
    try std.testing.expect(@TypeOf(renesas.fpb_ra4t1.attachBlocks) != void);
    try std.testing.expectEqual(@as(u64, 24_000_000), himax.grove_vision_ai_v2.timer_hz);
}
