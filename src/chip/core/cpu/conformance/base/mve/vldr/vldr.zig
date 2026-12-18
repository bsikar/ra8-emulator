//! vldr: the files of src/chip/core/cpu/conformance/base/mve/vldr/.

pub const vectors = @import("vectors.zig");
pub const wide_vectors = @import("wide_vectors.zig");

test {
    _ = vectors;
    _ = wide_vectors;
}
