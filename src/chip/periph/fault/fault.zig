//! fault: the files of src/chip/periph/fault/.

pub const clear = @import("clear.zig");
pub const status = @import("status.zig");

test {
    _ = status;
}
