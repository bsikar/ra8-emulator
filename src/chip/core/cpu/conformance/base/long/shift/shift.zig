//! shift: the files of src/chip/core/cpu/conformance/base/long/shift/.

pub const reg_vectors = @import("reg_vectors.zig");
pub const sat64_vectors = @import("sat64_vectors.zig");
pub const sat_vectors = @import("sat_vectors.zig");
pub const vectors = @import("vectors.zig");

test {
    _ = reg_vectors;
    _ = sat64_vectors;
    _ = sat_vectors;
    _ = vectors;
}
