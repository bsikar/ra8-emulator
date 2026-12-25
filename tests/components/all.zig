//! Cross-module host and fixture integration tests for off-chip parts.
//! Pure single-module unit tests live inline under src/components/.

test {
    _ = @import("touch_gt911/gt911_test.zig");
    _ = @import("sd_card/bus_card_image_test.zig");
    _ = @import("sd_card/image_test.zig");
    _ = @import("sd_card/mkimage_test.zig");
    _ = @import("esp32c6_hosted/net_test.zig");
    _ = @import("esp32c6_hosted/replay_test.zig");
    _ = @import("esp32c6_hosted/scan_test.zig");
    _ = @import("esp32c6_hosted/tape/tape_test.zig");
    _ = @import("../extra_fuzz_test.zig");
}
