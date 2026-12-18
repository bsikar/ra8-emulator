//! imm: the files of src/chip/core/cpu/conformance/base/imm/.

pub const arith_vectors = @import("arith_vectors.zig");
pub const logic_vectors = @import("logic_vectors.zig");

test {
    _ = arith_vectors;
    _ = logic_vectors;
}
