//! int: the files of src/chip/core/cpu/conformance/base/mve/int/.

pub const mulh_vectors = @import("mulh_vectors.zig");
pub const pair_vectors = @import("pair_vectors.zig");
pub const scalar_vectors = @import("scalar_vectors.zig");
pub const shift_vectors = @import("shift_vectors.zig");
pub const vectors = @import("vectors.zig");
pub const vmla_vectors = @import("vmla_vectors.zig");
pub const vqdmlah_vectors = @import("vqdmlah_vectors.zig");

test {
    _ = mulh_vectors;
    _ = pair_vectors;
    _ = scalar_vectors;
    _ = shift_vectors;
    _ = vmla_vectors;
    _ = vqdmlah_vectors;
}
