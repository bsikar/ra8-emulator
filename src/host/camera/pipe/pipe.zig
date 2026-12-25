//! pipe: the files of src/host/camera/pipe/.

pub const input = @import("input.zig");
pub const windows = @import("windows.zig");

test {
    _ = input;
    _ = windows;
}
