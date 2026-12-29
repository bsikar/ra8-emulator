//! Tests for RA4T1 silicon machine and peripheral blocks (`src/chip/vendor/renesas/ra4t1/`).
test {
    _ = @import("machine.zig");
    _ = @import("peripherals.zig");
    _ = @import("snapshot.zig");
}
