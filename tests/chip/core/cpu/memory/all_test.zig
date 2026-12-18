//! Covers src/chip/core/cpu/memory/all.zig by pulling in each file's tests.
test {
    _ = @import("observer_test.zig");
    _ = @import("store_test.zig");
    _ = @import("load_test.zig");
    _ = @import("store_families_test.zig");
    _ = @import("writer_boundary_test.zig");
}
