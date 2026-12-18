//! Renesas development-board wiring profiles.
const std = @import("std");

pub const fpb_ra4t1 = @import("fpb_ra4t1.zig");
pub const fpb_ra8e1 = @import("fpb_ra8e1.zig");

test {
    std.testing.refAllDecls(@This());
}

test "renesas board namespace exports FPB-RA8E1 and FPB-RA4T1 wiring" {
    try std.testing.expect(@TypeOf(fpb_ra8e1.attach) != void);
    try std.testing.expect(@TypeOf(fpb_ra4t1.bind) != void);
    try std.testing.expect(@TypeOf(fpb_ra4t1.tick) != void);
}
