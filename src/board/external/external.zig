//! external: the files of src/board/external/.

const std = @import("std");

pub const backing = @import("backing.zig");
pub const memory = @import("memory.zig");

test {
    std.testing.refAllDecls(@This());
}
