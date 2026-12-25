//! History move tests that depend on test_paths and stay under tests/host/.
test {
    _ = @import("bridge.zig");
    _ = @import("windows.zig");
}
