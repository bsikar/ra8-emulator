//! The MVE share of the test root: every test file under
//! tests/chip/core/cpu/mve/, pulled in by tests/all.zig.
test {
    _ = @import("float_lane_mask_test.zig");
}
