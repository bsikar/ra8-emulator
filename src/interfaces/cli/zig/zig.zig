//! zig: the files of src/interfaces/cli/zig/.

pub const debug_front = @import("debug_front.zig");
pub const run = @import("run.zig");

test {
    _ = debug_front;
}
