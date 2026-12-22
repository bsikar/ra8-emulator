//! Versioned project data; no implicit compiler discovery or unrestricted recipes.
const std = @import("std");

const build = @import("../root.zig").build;
const paths = @import("../workspace/path.zig");
const source_map = @import("map.zig");
const targets = @import("../toolchain/target.zig");

pub const Mapping = struct { host: []const u8 = ".", client: []const u8 };
pub const Recipe = struct {
    name: []const u8,
    step: []const u8 = "",
    options: []const u8 = "[]",
    artifact: []const u8,
    timeout_ms: u32 = 300_000,
    pub fn request(self: Recipe) build.request.Request {
        return .{
            .step = self.step,
            .options = self.options,
            .artifact = self.artifact,
            .timeout_ms = self.timeout_ms,
            .pin_build_file = true,
        };
    }
};
pub const Config = struct {
    version: u32,
    root: []const u8 = ".",
    target: []const u8,
    compiler: ?[]const u8 = null,
    recipes: []const Recipe,
    source_mappings: []const Mapping = &.{},
};

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Config) {
    if (bytes.len > 65_536) return error.ProjectConfigLimit;
    const parsed = try std.json.parseFromSlice(Config, allocator, bytes, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    const value = parsed.value;
    if (value.version != 1) return error.UnsupportedProjectVersion;
    _ = try targets.find(value.target);
    var buffer: [4096]u8 = undefined;
    _ = try paths.normalize(value.root, &buffer);
    if (value.compiler) |compiler| try build.Runner.validateCompiler(compiler);
    if (value.recipes.len == 0 or
        value.recipes.len > 16 or
        value.source_mappings.len > 16) return error.ProjectConfigLimit;
    try validateRecipes(allocator, value.recipes);
    try validateMappings(value.source_mappings, &buffer);
    return parsed;
}

fn validateRecipes(allocator: std.mem.Allocator, recipes: []const Recipe) !void {
    for (recipes, 0..) |recipe, index| {
        if (recipe.name.len == 0 or recipe.name.len > 64 or recipe.artifact.len == 0) return error.InvalidProjectRecipe;
        if (hasDuplicateRecipe(recipes[0..index], recipe.name)) return error.DuplicateProjectRecipe;
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const checked = try build.request.parse(arena.allocator(), recipe.request());
        if (checked.artifact.len == 0) return error.InvalidProjectRecipe;
    }
}

fn hasDuplicateRecipe(priors: []const Recipe, name: []const u8) bool {
    for (priors) |prior| {
        if (std.mem.eql(u8, prior.name, name)) return true;
    }
    return false;
}

fn validateMappings(mappings: []const Mapping, buffer: *[4096]u8) !void {
    for (mappings, 0..) |mapping, index| {
        const host = try paths.normalize(mapping.host, buffer);
        var client_buffer: [4096]u8 = undefined;
        const client = try validateClientPath(mapping.client, &client_buffer);
        try checkDuplicateMapping(mappings[0..index], host, client);
    }
}

fn validateClientPath(raw: []const u8, client_buffer: *[4096]u8) ![]const u8 {
    if (raw.len == 0 or raw.len > 2048 or std.mem.indexOfScalar(u8, raw, 0) != null) {
        return error.InvalidSourceMapping;
    }
    const is_abs_win = std.fs.path.isAbsoluteWindows(raw) and std.fs.path.diskDesignatorWindows(raw).len != 0;
    if (!std.fs.path.isAbsolutePosix(raw) and !is_abs_win) return error.InvalidSourceMapping;
    const client = try source_map.normalize(raw, client_buffer);
    if (std.mem.startsWith(u8, client, "//") and std.fs.path.diskDesignatorWindows(client).len == 0) {
        return error.InvalidSourceMapping;
    }
    return client;
}

fn checkDuplicateMapping(priors: []const Mapping, host: []const u8, client: []const u8) !void {
    for (priors) |prior| {
        var prior_host: [4096]u8 = undefined;
        var prior_client: [4096]u8 = undefined;
        const normalized_client = try source_map.normalize(prior.client, &prior_client);
        const same_host = std.mem.eql(u8, try paths.normalize(prior.host, &prior_host), host);
        const same_client = client.len == normalized_client.len and source_map.prefix(client, normalized_client);
        if (same_host or same_client) return error.DuplicateSourceMapping;
    }
}

pub fn findRecipe(config: Config, name: []const u8) !Recipe {
    for (config.recipes) |item| if (std.mem.eql(u8, name, item.name)) return item;
    return error.UnknownProjectRecipe;
}

const self_mod = @This();

test "project configuration rejects incompatible versions, escaping roots and invalid explicit compilers" {
    const a = std.testing.allocator;
    try std.testing.expectError(
        error.UnsupportedProjectVersion,
        self_mod.parse(
            a,
            "{\"version\":2,\"target\":\"ra8d2\",\"recipes\":[]}",
        ),
    );
    try std.testing.expectError(
        error.InvalidPath,
        self_mod.parse(
            a,
            "{\"version\":1,\"root\":\"../outside\",\"target\":\"ra8d2\",\"recipes\":[]}",
        ),
    );
    try std.testing.expectError(
        error.InvalidCompiler,
        self_mod.parse(
            a,
            "{\"version\":1,\"compiler\":\"zig\",\"target\":\"ra8d2\",\"recipes\":[]}",
        ),
    );
    try std.testing.expectError(
        error.DuplicateProjectRecipe,
        self_mod.parse(
            a,
            "{\"version\":1,\"target\":\"ra8d2\",\"recipes\":[{\"name\":\"debug" ++
                "\",\"artifact\":\"bin/fw.elf\"},{\"name\":\"debug\",\"artifact\":\"other.elf\"}]}",
        ),
    );
    const parsed = try self_mod.parse(
        a,
        "{\"version\":1,\"target\":\"ra8d2\",\"recipes\":[{\"name\":\"debug" ++
            "\",\"artifact\":\"bin/fw.elf\"}],\"source_mappings\":[{\"client\":\"C:/phone/project\"}]}",
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings("bin/fw.elf", (try self_mod.findRecipe(parsed.value, "debug")).artifact);
    try std.testing.expectError(error.UnknownProjectRecipe, self_mod.findRecipe(parsed.value, "old"));
}
