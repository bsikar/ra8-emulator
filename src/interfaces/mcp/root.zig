//! `ra8_mcp`: embedded single-binary MCP `2025-06-18` server engine for
//! `ra8_emulator mcp` (Modes 1 & 2, RFC 0001 Rev 2).
pub const bridge = @import("bridge.zig");
pub const cli = @import("cli.zig");
pub const completion = @import("completion.zig");
pub const policy = @import("policy.zig");
pub const prompts = @import("prompts.zig");
pub const resources = @import("resources.zig");
pub const rpc_link = @import("rpc_link.zig");
pub const sandbox = @import("sandbox.zig");
pub const state = @import("state.zig");
pub const subscriptions = @import("subscriptions.zig");
pub const tools_analysis = @import("tools_analysis.zig");
pub const tools_exec = @import("tools_exec.zig");
pub const tools_inspect = @import("tools_inspect.zig");
pub const tools_lab = @import("tools_lab.zig");
pub const tools_session = @import("tools_session.zig");
pub const ws_client = @import("ws_client.zig");

test {
    _ = policy;
    _ = sandbox;
    _ = subscriptions;
    _ = prompts;
    _ = completion;
    _ = ws_client;
    _ = cli;
}
