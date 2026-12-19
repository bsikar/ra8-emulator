//! CPU structural coverage and MC/DC tracking (`ra8_chip.core.cpu.coverage`).
pub const mcdc = @import("mcdc.zig");
pub const recorder = @import("recorder.zig");

pub const McdcTracker = mcdc.McdcTracker;
pub const Recorder = recorder.Recorder;

// --- tests ---

test {
    _ = recorder;
    _ = mcdc;
}
