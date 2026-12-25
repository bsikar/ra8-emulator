//! Covers src/chip/core/cpu/memory/all.zig by pulling in each file's tests.
test {
    _ = @import("observer.zig");
    _ = @import("store.zig");
    _ = @import("load.zig");
    _ = @import("store_families.zig");
    _ = @import("writer_boundary.zig");
}
