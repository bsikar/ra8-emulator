//! Cortex-M85 optional cycle-accurate timing mode (RA8EMU-1463..1465).
pub const cache_model = @import("cache_model.zig");
pub const calibration = @import("calibration.zig");
pub const pipeline = @import("pipeline.zig");
pub const wait_state = @import("wait_state.zig");

test {
    _ = wait_state;
    _ = cache_model;
    _ = pipeline;
    _ = calibration;
}
