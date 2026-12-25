//! MCP `completion/complete` handler for `{core}`, `{block}`, `{target}`, and branch IDs.
const mcp = @import("mcp");
const std = @import("std");

const default_cores = [_][]const u8{ "cpu0", "cpu1" };
const default_blocks = [_][]const u8{
    "adc0",  "canfd0", "dmac0", "dtc",   "glcdc", "gpt0", "i3c0", "icu",
    "iwdt",  "mipi",   "ospi0", "poeg",  "port0", "rtc",  "sci0", "sci1",
    "sdhi0", "spi0",   "sysc",  "usbhs", "wdt",
};

pub const CompletionProvider = struct {
    /// Optional callback returning live peripheral block names or branch IDs.
    userdata: ?*anyopaque = null,
    blocks_fn: ?*const fn (?*anyopaque, std.mem.Allocator) []const []const u8 = null,
    branches_fn: ?*const fn (?*anyopaque, std.mem.Allocator) []const []const u8 = null,
    symbols_fn: ?*const fn (?*anyopaque, std.mem.Allocator, []const u8) []const []const u8 = null,

    pub fn register(self: *CompletionProvider, router: *mcp.Router) void {
        router.setCompletionHandler(self, handleComplete);
    }
};

fn filterPrefix(
    arena: std.mem.Allocator,
    candidates: []const []const u8,
    prefix: []const u8,
) !mcp.protocol.CompletionResult {
    var out: std.ArrayList([]const u8) = .empty;
    for (candidates) |cand| {
        if (prefix.len == 0 or std.ascii.startsWithIgnoreCase(cand, prefix)) {
            try out.append(arena, cand);
            if (out.items.len >= 32) break;
        }
    }
    const vals = try out.toOwnedSlice(arena);
    return .{
        .values = vals,
        .total = vals.len,
        .hasMore = false,
    };
}

fn handleComplete(
    raw_ud: ?*anyopaque,
    ctx: *mcp.RequestContext,
    _: mcp.protocol.CompletionRef,
    arg: mcp.protocol.CompletionArgument,
) anyerror!mcp.protocol.CompletionResult {
    const provider: *const CompletionProvider = @ptrCast(@alignCast(raw_ud.?));

    if (std.mem.eql(u8, arg.name, "core")) {
        return filterPrefix(ctx.arena, &default_cores, arg.value);
    }
    if (std.mem.eql(u8, arg.name, "block") or std.mem.eql(u8, arg.name, "peripheral")) {
        const blocks = if (provider.blocks_fn) |f| f(provider.userdata, ctx.arena) else &default_blocks;
        return filterPrefix(ctx.arena, if (blocks.len > 0) blocks else &default_blocks, arg.value);
    }
    if (std.mem.eql(u8, arg.name, "branch") or std.mem.eql(u8, arg.name, "branch_id")) {
        const branches = if (provider.branches_fn) |f| f(provider.userdata, ctx.arena) else &[_][]const u8{"0"};
        return filterPrefix(ctx.arena, branches, arg.value);
    }
    if (std.mem.eql(u8, arg.name, "target") or std.mem.eql(u8, arg.name, "symbol")) {
        if (provider.symbols_fn) |f| {
            return filterPrefix(ctx.arena, f(provider.userdata, ctx.arena, arg.value), arg.value);
        }
    }
    return .{ .values = &.{}, .total = 0, .hasMore = false };
}

test "completion/complete filters core and peripheral block prefixes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var provider: CompletionProvider = .{};
    var ctx: mcp.RequestContext = .{
        .gpa = std.testing.allocator,
        .arena = arena.allocator(),
        .io = std.testing.io,
    };

    const cores = try handleComplete(&provider, &ctx, .{ .resource = "ra8://core/{core}/registers" }, .{ .name = "core", .value = "cpu" });
    try std.testing.expectEqual(@as(usize, 2), cores.values.len);

    const sci = try handleComplete(&provider, &ctx, .{ .resource = "ra8://core/{core}/periph/{block}" }, .{ .name = "block", .value = "sci" });
    try std.testing.expectEqual(@as(usize, 2), sci.values.len);
    try std.testing.expectEqualStrings("sci0", sci.values[0]);
}
