//! Covers src/chip/core/cpu/exception/all.zig.
test {
    _ = @import("hidden_test.zig");
    _ = @import("fp_handler_test.zig");
    _ = @import("clronret_test.zig");
    _ = @import("cross_test.zig");
    _ = @import("eci_test.zig");
    _ = @import("fp_switch_test.zig");
    _ = @import("ts_frame_test.zig");
}
