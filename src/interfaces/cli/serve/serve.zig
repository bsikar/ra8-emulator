//! serve: the files of src/interfaces/cli/serve/.

pub const agent = @import("agent.zig");
pub const agent_link = @import("agent_link.zig");
pub const auth_rate = @import("auth_rate.zig");
pub const auth_resolve = @import("auth_resolve.zig");
pub const discovery = @import("discovery.zig");
const flags = @import("flags.zig");
pub const jlink = @import("jlink.zig");
pub const listen = @import("listen.zig");
pub const loop = @import("loop.zig");
pub const main = @import("main.zig");
pub const mux = @import("mux.zig");
pub const observer_ctx = @import("observer_ctx.zig");
pub const workbench = @import("workbench.zig");

test {
    _ = agent;
    _ = auth_rate;
    _ = auth_resolve;
    _ = flags;
    _ = jlink;
    _ = loop;
    _ = main;
    _ = mux;
    _ = observer_ctx;
    _ = workbench;
}
