//! Root aggregator for MCP conformance, stdio E2E, and Mode 3 HTTP E2E tests.
test {
    _ = @import("conformance_test.zig");
    _ = @import("http_e2e_test.zig");
    _ = @import("stdio_e2e_test.zig");
}
