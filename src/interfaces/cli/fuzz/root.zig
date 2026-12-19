//! CLI frontend for `ra8_emulator fuzz` (RA8EMU-1442, RA8EMU-1443).
const std = @import("std");

pub const args = @import("args.zig");
pub const cow_adapter = @import("cow_adapter.zig");
pub const io_store = @import("io_store.zig");
pub const runner = @import("runner.zig");

pub const run = runner.run;

test {
    std.testing.refAllDecls(@This());
}
