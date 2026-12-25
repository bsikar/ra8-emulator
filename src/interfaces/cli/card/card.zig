//! card: the files of src/interfaces/cli/card/.

pub const apps = @import("apps.zig");
pub const setup = @import("setup.zig");

test {
    _ = apps;
}
