//! imm: the files of src/chip/core/cpu/ops/imm/.

pub const arith = @import("arith.zig");
pub const fields = @import("fields.zig");
pub const logic = @import("logic.zig");

test {
    _ = fields;
}
