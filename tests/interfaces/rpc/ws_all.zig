//! Bundle runner for remaining WebSocket and metrics stress tests (RA8EMU-1241).
test {
    _ = @import("ws_stress.zig");
    _ = @import("session/metrics_stress.zig");
    _ = @import("session/metrics_rapid.zig");
}
