//! `ra8_emulator cluster`: multi-board Virtual Lab CLI module (RA8EMU-1453, 1456..1460, 1599).
pub const bridge = @import("bridge.zig");
pub const bridge_codecs = @import("bridge_codecs.zig");
pub const config = @import("config.zig");
pub const recorders = @import("recorders.zig");
pub const runner = @import("runner.zig");
pub const wireshark = @import("wireshark.zig");

pub const run = runner.main;

test {
    _ = bridge;
    _ = bridge_codecs;
    _ = config;
    _ = recorders;
    _ = runner;
    _ = wireshark;
}
