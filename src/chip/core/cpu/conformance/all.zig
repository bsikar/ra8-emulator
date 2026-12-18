//! The conformance vectors and their base cases, as `cpu.conformance`.
pub const base = @import("base/all.zig");
pub const vector = @import("vector.zig");

test {
    _ = base;
    _ = vector;
}
