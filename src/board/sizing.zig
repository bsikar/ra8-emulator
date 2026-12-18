//! The board memory-configuration sweep (RA8EMU-645), as `ra8_board.sizing`.
//! The index file for src/board/sizing.
const std = @import("std");

pub const matrix = @import("sizing/matrix.zig");
pub const nmt = @import("sizing/nmt.zig");
pub const sweep = @import("sizing/sweep.zig");
pub const workload = @import("sizing/workload.zig");

test {
    std.testing.refAllDecls(@This());
}
