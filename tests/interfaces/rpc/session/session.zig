//! Session RPC integration test registry (tests requiring external fixtures or test_paths).
test {
    _ = @import("advance.zig");
    _ = @import("advance_transport.zig");
    _ = @import("branch.zig");
    _ = @import("cores.zig");
    _ = @import("diff.zig");
    _ = @import("disasm.zig");
    _ = @import("intervene.zig");
    _ = @import("nav_rpc.zig");
    _ = @import("rcont.zig");
    _ = @import("seek.zig");
    _ = @import("timeline_trace.zig");
}
