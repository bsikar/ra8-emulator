//! Root aggregator for MCP conformance, superpowers, stdio E2E, and Mode 3 HTTP E2E tests.
test {
    _ = @import("conformance.zig");
    _ = @import("http_e2e.zig");
    _ = @import("stdio_e2e.zig");
    _ = @import("superpowers.zig");
}
