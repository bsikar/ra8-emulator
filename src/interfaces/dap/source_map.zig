//! Bidirectional sourceMap path rewriting for DAP launch/attach configs (RA8EMU-1708).
const std = @import("std");

const inspection = @import("inspection.zig");
const p = @import("protocol.zig");

pub const max_rules: usize = 16;

pub const Rule = struct {
    elf_prefix: []u8,
    local_prefix: []u8,
};

pub const SourceMap = struct {
    rules: [max_rules]Rule = undefined,
    count: usize = 0,

    pub fn deinit(self: *SourceMap, allocator: std.mem.Allocator) void {
        for (self.rules[0..self.count]) |r| {
            allocator.free(r.elf_prefix);
            allocator.free(r.local_prefix);
        }
        self.count = 0;
    }

    /// Parse optional `"sourceMap": { "<elf_prefix>": "<local_prefix>" }` from launch/attach args.
    pub fn parse(self: *SourceMap, allocator: std.mem.Allocator, value: p.Value) !void {
        self.deinit(allocator);
        if (value == .null) return;
        if (value != .object) return error.InvalidArguments;
        var it = value.object.iterator();
        while (it.next()) |entry| {
            if (self.count >= max_rules) break;
            if (entry.value_ptr.* != .string) return error.InvalidArguments;
            const elf_p = try normalizeDup(allocator, entry.key_ptr.*);
            errdefer allocator.free(elf_p);
            const loc_p = try normalizeDup(allocator, entry.value_ptr.string);
            self.rules[self.count] = .{ .elf_prefix = elf_p, .local_prefix = loc_p };
            self.count += 1;
        }
    }

    pub fn sources(self: *SourceMap) ?inspection.Sources {
        if (self.count == 0) return null;
        return .{ .context = self, .pathFn = mapPath };
    }

    fn mapPath(ctx: *anyopaque, path: []const u8, to_client: bool, buf: []u8) anyerror![]const u8 {
        const self: *const SourceMap = @ptrCast(@alignCast(ctx));
        var norm_buf: [4096]u8 = undefined;
        const norm = normalizeInto(path, &norm_buf);
        for (self.rules[0..self.count]) |r| {
            const from = if (to_client) r.elf_prefix else r.local_prefix;
            const to = if (to_client) r.local_prefix else r.elf_prefix;
            if (matchPrefix(norm, from)) |rest| {
                return joinMapped(to, rest, buf);
            }
        }
        if (norm.len > buf.len) return error.PathTooLong;
        @memcpy(buf[0..norm.len], norm);
        return buf[0..norm.len];
    }
};

fn normalizeDup(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, raw, "/\\");
    const out = try allocator.alloc(u8, trimmed.len);
    for (trimmed, 0..) |c, i| {
        out[i] = if (c == '\\') '/' else c;
    }
    return out;
}

fn normalizeInto(raw: []const u8, buf: []u8) []const u8 {
    const n = @min(raw.len, buf.len);
    for (raw[0..n], 0..) |c, i| {
        buf[i] = if (c == '\\') '/' else c;
    }
    return buf[0..n];
}

fn matchPrefix(path: []const u8, prefix: []const u8) ?[]const u8 {
    if (prefix.len == 0 or path.len < prefix.len) return null;
    if (!std.mem.startsWith(u8, path, prefix)) return null;
    if (path.len == prefix.len) return "";
    if (path[prefix.len] == '/') return path[prefix.len..];
    return null;
}

fn joinMapped(to: []const u8, rest: []const u8, buf: []u8) ![]const u8 {
    if (to.len + rest.len > buf.len) return error.PathTooLong;
    @memcpy(buf[0..to.len], to);
    @memcpy(buf[to.len..][0..rest.len], rest);
    return buf[0 .. to.len + rest.len];
}

test "sourceMap rewrites Docker/WSL paths bidirectionally for stackTrace and setBreakpoints (RA8EMU-1708)" {
    var parsed = try std.json.parseFromSlice(
        p.Value,
        std.testing.allocator,
        "{\"/build/fw\":\"C:\\\\work\\\\fw\"}",
        .{},
    );
    defer parsed.deinit();

    var sm: SourceMap = .{};
    try sm.parse(std.testing.allocator, parsed.value);
    defer sm.deinit(std.testing.allocator);

    const src = sm.sources().?;
    var buf: [256]u8 = undefined;
    const client_path = try src.pathFn(src.context, "/build/fw/src/main.c", true, &buf);
    try std.testing.expectEqualStrings("C:/work/fw/src/main.c", client_path);

    const elf_path = try src.pathFn(src.context, "C:\\work\\fw\\src\\main.c", false, &buf);
    try std.testing.expectEqualStrings("/build/fw/src/main.c", elf_path);
}
