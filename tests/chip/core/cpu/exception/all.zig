//! Covers src/chip/core/cpu/exception/all.zig.
test {
    _ = @import("hidden.zig");
    _ = @import("fp_handler.zig");
    _ = @import("clronret.zig");
    _ = @import("cross.zig");
    _ = @import("eci.zig");
    _ = @import("fp_switch.zig");
    _ = @import("ts_frame.zig");
}
