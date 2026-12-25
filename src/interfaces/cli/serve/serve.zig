//! serve: the files of src/interfaces/cli/serve/.

pub const agent = @import("agent.zig");
pub const agent_link = @import("agent_link.zig");
pub const discovery = @import("discovery.zig");
const flags = @import("flags.zig");
pub const jlink = @import("jlink.zig");
pub const listen = @import("listen.zig");
pub const loop = @import("loop.zig");
pub const main = @import("main.zig");
pub const mux = @import("mux.zig");
pub const workbench = @import("workbench.zig");

test {
    _ = agent;
    _ = flags;
    _ = jlink;
    _ = loop;
    _ = main;
    _ = mux;
    _ = workbench;
}
