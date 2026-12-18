//! float: the files of src/chip/core/cpu/conformance/base/mve/float/.

pub const cvt = @import("cvt/cvt.zig");
pub const fma_vectors = @import("fma_vectors.zig");
pub const maxnm_vectors = @import("maxnm_vectors.zig");
pub const maxnma_vectors = @import("maxnma_vectors.zig");
pub const maxnmv_vectors = @import("maxnmv_vectors.zig");
pub const rint_vectors = @import("rint_vectors.zig");
pub const scalar_vectors = @import("scalar_vectors.zig");
pub const unary_vectors = @import("unary_vectors.zig");
pub const vcadd_vectors = @import("vcadd_vectors.zig");
pub const vcmla_vectors = @import("vcmla_vectors.zig");
pub const vcmul_vectors = @import("vcmul_vectors.zig");
pub const vectors = @import("vectors.zig");

test {
    _ = cvt;
    _ = fma_vectors;
    _ = maxnm_vectors;
    _ = maxnma_vectors;
    _ = maxnmv_vectors;
    _ = rint_vectors;
    _ = scalar_vectors;
    _ = unary_vectors;
    _ = vcadd_vectors;
    _ = vcmla_vectors;
    _ = vcmul_vectors;
    _ = vectors;
}
