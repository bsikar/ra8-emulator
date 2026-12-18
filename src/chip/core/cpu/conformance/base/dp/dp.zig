//! dp: the files of src/chip/core/cpu/conformance/base/dp/.

pub const reg_vectors = @import("reg_vectors.zig");
pub const shifted_vectors = @import("shifted_vectors.zig");

test {
    _ = reg_vectors;
    _ = shifted_vectors;
}
