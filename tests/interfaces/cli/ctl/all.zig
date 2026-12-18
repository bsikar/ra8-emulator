//! Aggregated end-to-end tests for `ctl` subcommands.
test {
    _ = @import("write_test.zig");
    _ = @import("set_var_test.zig");
}
