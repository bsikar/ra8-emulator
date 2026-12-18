//! fp: the files of src/chip/core/cpu/conformance/base/fp/.

pub const arith_vectors = @import("arith_vectors.zig");
pub const convert_vectors = @import("convert_vectors.zig");
pub const directed_vectors = @import("directed_vectors.zig");
pub const mem_vectors = @import("mem_vectors.zig");
pub const move_vectors = @import("move_vectors.zig");
pub const system_vectors = @import("system_vectors.zig");
pub const unary_vectors = @import("unary_vectors.zig");

test {
    _ = arith_vectors;
    _ = convert_vectors;
    _ = directed_vectors;
    _ = mem_vectors;
    _ = move_vectors;
    _ = system_vectors;
    _ = unary_vectors;
}
