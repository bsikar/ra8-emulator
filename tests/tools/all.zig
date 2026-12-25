//! Every test under tests/tools, one per tool in tools/.
test {
    _ = @import("gate.zig");
    _ = @import("terms.zig");
    _ = @import("example_probes.zig");
    _ = @import("example_table.zig");
    _ = @import("example_budgets.zig");
    _ = @import("example_options.zig");
    _ = @import("example_expect.zig");
    _ = @import("memory_writer_guard.zig");
}
