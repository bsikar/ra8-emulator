//! shift: the files of src/chip/core/cpu/conformance/base/shift/.

pub const imm_vectors = @import("imm_vectors.zig");
pub const reg_vectors = @import("reg_vectors.zig");

test {
    _ = imm_vectors;
    _ = reg_vectors;
}
