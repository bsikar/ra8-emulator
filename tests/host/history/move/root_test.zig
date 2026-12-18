//! History move tests that depend on test_paths and stay under tests/host/.
test {
    _ = @import("bridge_test.zig");
    _ = @import("windows_test.zig");
}
