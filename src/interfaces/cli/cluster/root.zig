//! `ra8_emulator cluster`: multi-board Virtual Lab CLI module (RA8EMU-1453, 1456..1460).
pub const config = @import("config.zig");
pub const runner = @import("runner.zig");
pub const wireshark = @import("wireshark.zig");

pub const run = runner.main;

test {
    _ = config;
    _ = runner;
    _ = wireshark;
}
