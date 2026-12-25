//! Shared bridge state handed to MCP tool, resource, prompt, and completion handlers.
const mcp = @import("mcp");
const policy = @import("policy.zig");
const prompts = @import("prompts.zig");
const proto = @import("ra8_rpc").session.rpc;
const rpc_link = @import("rpc_link.zig");
const sandbox = @import("sandbox.zig");
const std = @import("std");
const subscriptions = @import("subscriptions.zig");

pub const CoreArg = enum { cpu0, cpu1 };

pub fn toProtoCore(c: CoreArg) proto.Core {
    return switch (c) {
        .cpu0 => .cpu0,
        .cpu1 => .cpu1,
    };
}

pub fn parseCoreName(name: []const u8) ?proto.Core {
    if (std.mem.eql(u8, name, "cpu0")) return .cpu0;
    if (std.mem.eql(u8, name, "cpu1")) return .cpu1;
    return null;
}

pub const BridgeState = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    link: *rpc_link.RpcLink,
    subs: *subscriptions.SubscriptionManager,
    guard: policy.GuardState,
    elf_jail: ?sandbox.ElfJail = null,
    prompt_store: prompts.PromptStore = .{},
    lease_held: bool = false,
    sandbox_report: sandbox.SandboxReport = .{ .os = "unknown" },

    pub fn jsonToolResult(ctx: *mcp.RequestContext, payload: anytype) !mcp.ToolResult {
        const text = try mcp.jsonrpc.stringifyAlloc(ctx.arena, payload);
        const sc = try mcp.jsonrpc.parseValueBounded(ctx.arena, text, .{
            .max_depth = 16,
            .max_keys = 256,
            .max_array_items = 4096,
            .max_bytes = 2 * 1024 * 1024,
        });
        const blocks = try ctx.arena.alloc(mcp.ContentBlock, 1);
        blocks[0] = .{ .text = .{ .text = text } };
        return .{ .content = blocks, .structuredContent = sc };
    }
};
