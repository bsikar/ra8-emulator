//! Cross-module host and fixture integration tests for off-chip parts.
//! Pure single-module unit tests live inline under src/components/.

test {
    _ = @import("touch_gt911/gt911.zig");
    _ = @import("sd_card/bus_card_image.zig");
    _ = @import("sd_card/image.zig");
    _ = @import("sd_card/mkimage.zig");
    _ = @import("esp32c6_hosted/net.zig");
    _ = @import("esp32c6_hosted/replay.zig");
    _ = @import("esp32c6_hosted/scan.zig");
    _ = @import("esp32c6_hosted/tape/tape.zig");
    _ = @import("../extra_fuzz.zig");
}
