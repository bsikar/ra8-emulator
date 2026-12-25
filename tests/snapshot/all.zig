//! Snapshot unit tests live inline under src/snapshot/ (RA8EMU-1475);
//! cross-module determinism and ShadowPool integration/stress suites live here
//! (RA8EMU-1505).
test {
    _ = @import("guest_snapshot_determinism_test.zig");
    _ = @import("shadow_pool_stress_test.zig");
}
