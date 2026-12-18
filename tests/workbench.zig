//! Host workbench policy and project lifecycle tests share the host suite.
test {
    _ = @import("toolchain.zig");
    _ = @import("interfaces/rpc/project_test.zig");
    _ = @import("interfaces/rpc/session/connection_test.zig");
    _ = @import("interfaces/cli/project/owner_test.zig");
}
