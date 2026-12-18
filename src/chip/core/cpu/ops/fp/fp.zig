//! fp: the files of src/chip/core/cpu/ops/fp/.

pub const arith = @import("arith.zig");
pub const convert = @import("convert.zig");
pub const directed = @import("directed.zig");
pub const gate = @import("gate.zig");
pub const mem = @import("mem.zig");
pub const move = @import("move.zig");
pub const regs = @import("regs.zig");
pub const system = @import("system.zig");
pub const unary = @import("unary.zig");

test {
    _ = regs;
}
