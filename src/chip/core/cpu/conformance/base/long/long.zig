//! long: the files of src/chip/core/cpu/conformance/base/long/.

pub const mul_vectors = @import("mul_vectors.zig");
pub const shift = @import("shift/shift.zig");

test {
    _ = mul_vectors;
    _ = shift;
}
