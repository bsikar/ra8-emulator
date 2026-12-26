//! Static `--auth-policy policy.json` loader enforcing owner-only file permissions
//! (`0600` / Windows owner DACL) and SHA-256 constant-time token matching (RA8EMU-1504).
const builtin = @import("builtin");
const std = @import("std");

const caps = @import("session/capabilities.zig");
const secret_file = @import("ra8_host").secret_file;

const Sha256 = std.crypto.hash.sha2.Sha256;

pub const max_policy_bytes: usize = 64 * 1024;
pub const max_entries: usize = 64;

pub const PolicyEntry = struct {
    id: [48]u8 = @splat(0),
    id_len: usize = 0,
    principal: [64]u8 = @splat(0),
    principal_len: usize = 0,
    token_sha256: [32]u8 = @splat(0),
    kind: caps.PrincipalKind = .mcp_observer,
    caps: caps.Cap = .{},
    quotas: caps.Quotas = .{},

    pub fn principalSlice(self: *const PolicyEntry) []const u8 {
        return self.principal[0..self.principal_len];
    }

    pub fn toPrincipal(self: *const PolicyEntry) caps.Principal {
        return .{
            .id = self.principalSlice(),
            .kind = self.kind,
            .caps = self.caps,
            .quotas = self.quotas,
            .is_mcp = self.kind.isMcp(),
        };
    }
};

pub const PolicyFile = struct {
    entries: [max_entries]PolicyEntry = @splat(.{}),
    count: usize = 0,

    /// Load and validate `path` after enforcing owner-only (`0600`/DACL) permissions.
    pub fn loadFile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !PolicyFile {
        return loadFileInDir(io, std.Io.Dir.cwd(), allocator, path);
    }

    pub fn loadFileInDir(
        io: std.Io,
        dir: std.Io.Dir,
        allocator: std.mem.Allocator,
        path: []const u8,
    ) !PolicyFile {
        const bytes = try readOwnerOnlyBytes(io, dir, allocator, path);
        defer allocator.free(bytes);
        return parseJson(allocator, bytes);
    }

    /// Parse `policy.json` containing `{ "tokens": [ { id, token_sha256, principal, kind, caps, quotas } ] }`.
    pub fn parseJson(allocator: std.mem.Allocator, json_bytes: []const u8) !PolicyFile {
        const parsed = try std.json.parseFromSlice(JsonRoot, allocator, json_bytes, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        var out: PolicyFile = .{};
        for (parsed.value.tokens) |item| {
            if (out.count >= max_entries) return error.TooManyPolicyEntries;
            out.entries[out.count] = try decodeEntry(item);
            out.count += 1;
        }
        return out;
    }

    /// Verify a bearer token against SHA-256 hashed entries in constant time.
    pub fn authenticate(self: *const PolicyFile, bearer: []const u8) ?caps.Principal {
        if (bearer.len == 0 or bearer.len > 256) return null;
        var digest: [32]u8 = undefined;
        Sha256.hash(bearer, &digest, .{});
        var matched_idx: ?usize = null;
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (std.crypto.timing_safe.eql([32]u8, entry.token_sha256, digest)) {
                matched_idx = i;
            }
        }
        const idx = matched_idx orelse return null;
        return self.entries[idx].toPrincipal();
    }
};

const JsonQuotas = struct {
    max_req_per_sec: ?u32 = null,
    burst_req: ?u32 = null,
    default_run_budget: ?u64 = null,
    max_read_memory_bytes: ?u32 = null,
};

const JsonToken = struct {
    id: []const u8,
    token_sha256: []const u8,
    principal: []const u8,
    kind: []const u8,
    caps: ?u64 = null,
    quotas: ?JsonQuotas = null,
};

const JsonRoot = struct {
    tokens: []const JsonToken,
};

fn decodeEntry(item: JsonToken) !PolicyEntry {
    if (item.id.len == 0 or item.id.len > 48) return error.InvalidPolicy;
    if (item.principal.len == 0 or item.principal.len > 64) return error.InvalidPolicy;
    if (item.token_sha256.len != 64) return error.InvalidPolicy;
    const kind = caps.PrincipalKind.parse(item.kind) orelse return error.InvalidPolicy;

    var entry: PolicyEntry = .{
        .id_len = item.id.len,
        .principal_len = item.principal.len,
        .kind = kind,
        .caps = if (item.caps) |bits| caps.Cap.fromInt(bits) else kind.defaultCaps(),
    };
    @memcpy(entry.id[0..item.id.len], item.id);
    @memcpy(entry.principal[0..item.principal.len], item.principal);
    _ = std.fmt.hexToBytes(&entry.token_sha256, item.token_sha256) catch return error.InvalidPolicy;
    if (item.quotas) |q| applyQuotas(&entry.quotas, q);
    return entry;
}

fn applyQuotas(dst: *caps.Quotas, q: JsonQuotas) void {
    if (q.max_req_per_sec) |v| dst.max_req_per_sec = v;
    if (q.burst_req) |v| dst.burst_req = v;
    if (q.default_run_budget) |v| dst.default_run_budget = v;
    if (q.max_read_memory_bytes) |v| dst.max_read_memory_bytes = v;
}

fn readOwnerOnlyBytes(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
) ![]u8 {
    return secret_file.readOwnerOnlyBytesInDir(io, dir, allocator, path, max_policy_bytes);
}

test "PolicyFile verifies SHA-256 static tokens, enforces mcp_hard_ceiling, and checks 0600 file perms" {
    const io = std.testing.io;
    var digest: [32]u8 = undefined;
    Sha256.hash("my-static-ai-secret", &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);

    var json_buf: [512]u8 = undefined;
    const json = try std.fmt.bufPrint(
        &json_buf,
        "{{\"tokens\":[{{\"id\":\"t1\",\"token_sha256\":\"{s}\",\"principal\":\"antigravity\"," ++
            "\"kind\":\"mcp_analyst\",\"caps\":{d}}}]}}",
        .{ &hex, caps.presets.human_workbench.toInt() },
    );

    const pol = try PolicyFile.parseJson(std.testing.allocator, json);
    try std.testing.expect(pol.authenticate("wrong-secret") == null);
    const principal = pol.authenticate("my-static-ai-secret").?;
    try std.testing.expectEqualStrings("antigravity", principal.id);
    try std.testing.expectEqual(caps.PrincipalKind.mcp_analyst, principal.kind);
    try std.testing.expect(!principal.effectiveCaps().hw_targets_control);
    try std.testing.expect(principal.effectiveCaps().emu_speculative_fork);

    if (builtin.os.tag != .windows) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        {
            var good = try tmp.dir.createFile(io, "policy.json", .{ .permissions = .fromMode(0o600) });
            defer good.close(io);
            try good.writeStreamingAll(io, json);
        }
        const loaded = try PolicyFile.loadFileInDir(io, tmp.dir, std.testing.allocator, "policy.json");
        try std.testing.expect(loaded.authenticate("my-static-ai-secret") != null);

        {
            var loose = try tmp.dir.createFile(io, "loose.json", .{ .permissions = .fromMode(0o644) });
            defer loose.close(io);
            try loose.setPermissions(io, .fromMode(0o644));
            try loose.writeStreamingAll(io, json);
        }
        try std.testing.expectError(
            error.InsecurePermissions,
            PolicyFile.loadFileInDir(io, tmp.dir, std.testing.allocator, "loose.json"),
        );
    }
}
