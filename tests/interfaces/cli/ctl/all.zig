//! Aggregated end-to-end tests for `ctl` subcommands.
test {
    _ = @import("write.zig");
    _ = @import("set_var.zig");
}
