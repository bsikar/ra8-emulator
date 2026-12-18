//! Session RPC integration test registry (tests requiring external fixtures or test_paths).
test {
    _ = @import("advance_test.zig");
    _ = @import("advance_transport_test.zig");
    _ = @import("branch_test.zig");
    _ = @import("cores_test.zig");
    _ = @import("diff_test.zig");
    _ = @import("disasm_test.zig");
    _ = @import("intervene_test.zig");
    _ = @import("nav_rpc_test.zig");
    _ = @import("rcont_test.zig");
    _ = @import("seek_test.zig");
    _ = @import("timeline_trace_test.zig");
}
