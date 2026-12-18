//! vcmp: the files of src/chip/core/cpu/conformance/base/mve/vcmp/.

pub const fp_vectors = @import("fp_vectors.zig");
pub const vectors = @import("vectors.zig");

test {
    _ = fp_vectors;
    _ = vectors;
}
