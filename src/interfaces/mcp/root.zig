//! `ra8_mcp`: embedded single-binary MCP `2025-11-25` server engine for
//! `ra8_emulator mcp` (Modes 1 & 2) and `serve --mcp-http` (Mode 3, RFC 0001 Rev 2).
pub const bridge = @import("bridge.zig");
pub const cli = @import("cli.zig");
pub const completion = @import("completion.zig");
pub const http_auth = @import("http_auth.zig");
pub const http_cli = @import("http_cli.zig");
pub const http_handlers = @import("http_handlers.zig");
pub const http_jwks_fetch = @import("http_jwks_fetch.zig");
pub const http_jwt = @import("http_jwt.zig");
pub const http_security = @import("http_security.zig");
pub const http_server = @import("http_server.zig");
pub const http_session = @import("http_session.zig");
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

pub const runWithRegistry = cli.runWithRegistry;
pub const serveWithRegistry = http_cli.serveWithRegistry;

test {
    _ = policy;
    _ = sandbox;
    _ = subscriptions;
    _ = prompts;
    _ = completion;
    _ = ws_client;
    _ = cli;
    _ = http_jwt;
    _ = http_auth;
    _ = http_security;
    _ = http_session;
    _ = http_server;
    _ = http_cli;
}
