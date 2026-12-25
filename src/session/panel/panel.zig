//! panel: the files of src/session/panel/.

pub const diff = @import("diff.zig");
pub const watch = @import("watch.zig");

test {
    _ = diff;
    _ = watch;
}
