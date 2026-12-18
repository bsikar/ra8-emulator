//! counted: the files of src/chip/core/cpu/counted/.

pub const bound = @import("bound.zig");
pub const trip = @import("trip.zig");

test {
    _ = bound;
    _ = trip;
}
