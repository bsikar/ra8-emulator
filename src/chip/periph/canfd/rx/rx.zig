//! rx: the files of src/chip/periph/canfd/rx/.

pub const config = @import("config.zig");
pub const status = @import("status.zig");

test {
    _ = config;
    _ = status;
}
