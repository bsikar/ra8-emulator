//! ldst: the files of src/chip/core/cpu/conformance/base/ldst/.

pub const imm_vectors = @import("imm_vectors.zig");
pub const reg = @import("reg/reg.zig");
pub const wide_vectors = @import("wide_vectors.zig");

test {
    _ = imm_vectors;
    _ = reg;
    _ = wide_vectors;
}
