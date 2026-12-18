//! gather: the files of src/chip/core/cpu/conformance/base/mve/gather/.

pub const imm_vectors = @import("imm_vectors.zig");
pub const vectors = @import("vectors.zig");

test {
    _ = imm_vectors;
    _ = vectors;
}
