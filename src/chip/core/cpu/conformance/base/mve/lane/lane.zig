//! lane: the files of src/chip/core/cpu/conformance/base/mve/lane/.

pub const move_vectors = @import("move_vectors.zig");
pub const pair_vectors = @import("pair_vectors.zig");

test {
    _ = move_vectors;
    _ = pair_vectors;
}
