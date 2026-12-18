//! dsp: the files of src/chip/core/cpu/conformance/base/dsp/.

pub const dual_vectors = @import("dual_vectors.zig");
pub const long_mul_vectors = @import("long_mul_vectors.zig");
pub const mul16_vectors = @import("mul16_vectors.zig");
pub const mulhi_vectors = @import("mulhi_vectors.zig");

test {
    _ = dual_vectors;
    _ = long_mul_vectors;
    _ = mul16_vectors;
    _ = mulhi_vectors;
}
