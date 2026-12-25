//! Owner-only secret token file loading (`--auth-token-file`, RA8EMU-1503).
//! Refuses files readable or writable by group/other on POSIX (`mode & 0o077 != 0`)
//! or with non-owner/non-privileged allow ACEs on Windows before reading bytes.
const builtin = @import("builtin");
const std = @import("std");

const w = std.os.windows;

pub const max_token_len: usize = 256;

pub const Error = error{
    InsecurePermissions,
    InvalidSecret,
    PermissionCheckUnavailable,
};

/// Read and trim a bearer token from `path` after verifying owner-only permissions.
pub fn readOwnerOnlyToken(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
) ![]u8 {
    return readOwnerOnlyTokenInDir(io, std.Io.Dir.cwd(), allocator, path);
}

/// Read and trim a bearer token relative to `dir` after verifying owner-only permissions.
pub fn readOwnerOnlyTokenInDir(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
) ![]u8 {
    var file = try dir.openFile(io, path, .{ .mode = .read_only, .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InsecurePermissions;
    try verifyOwnerOnly(file.handle);

    var raw: [max_token_len + 64]u8 = undefined;
    const count = try file.readPositional(io, &.{&raw}, 0);
    if (count == raw.len) return error.InvalidSecret;
    const trimmed = std.mem.trim(u8, raw[0..count], " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > max_token_len) return error.InvalidSecret;
    return allocator.dupe(u8, trimmed);
}

/// Read up to `max_bytes` from `path` relative to `dir` after verifying owner-only permissions.
pub fn readOwnerOnlyBytesInDir(
    io: std.Io,
    dir: std.Io.Dir,
    allocator: std.mem.Allocator,
    path: []const u8,
    max_bytes: usize,
) ![]u8 {
    var file = try dir.openFile(io, path, .{ .mode = .read_only, .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.InsecurePermissions;
    try verifyOwnerOnly(file.handle);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var offset: u64 = 0;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = try file.readPositional(io, &.{&chunk}, offset);
        if (n == 0) break;
        if (out.items.len + n > max_bytes) return error.StreamTooLong;
        try out.appendSlice(allocator, chunk[0..n]);
        offset += n;
    }
    return out.toOwnedSlice(allocator);
}

fn verifyOwnerOnly(handle: std.Io.File.Handle) Error!void {
    switch (builtin.os.tag) {
        .windows => try Windows.verifyOwnerOnly(handle),
        .linux => {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            const req: linux.STATX = .{ .UID = true, .MODE = true };
            if (linux.errno(linux.statx(handle, "", linux.AT.EMPTY_PATH, req, &st)) != .SUCCESS) {
                return error.PermissionCheckUnavailable;
            }
            if (!st.mask.UID or !st.mask.MODE) return error.PermissionCheckUnavailable;
            try posixCheck(st.uid, linux.geteuid(), st.mode);
        },
        else => {
            var st: std.posix.Stat = undefined;
            if (std.c.fstat(handle, &st) != 0) return error.PermissionCheckUnavailable;
            try posixCheck(st.uid, std.c.geteuid(), st.mode);
        },
    }
}

fn posixCheck(owner: u32, current: u32, mode: u32) Error!void {
    if (owner != current) return error.InsecurePermissions;
    if (mode & 0o077 != 0) return error.InsecurePermissions;
}

const Windows = struct {
    const Acl = extern struct { revision: u8, reserved: u8, size: u16, count: u16, reserved2: u16 };
    const Header = extern struct { kind: u8, flags: u8, size: u16 };
    const Allowed = extern struct { header: Header, mask: u32, sid_start: u32 };
    const ace_allowed: u8 = 0;
    const well_known_local_system: u32 = 22;
    const well_known_builtin_admins: u32 = 26;

    extern "advapi32" fn GetSecurityInfo(
        handle: w.HANDLE,
        object_type: u32,
        security_info: u32,
        owner: ?*?*anyopaque,
        group: ?*?*anyopaque,
        dacl: ?*?*Acl,
        sacl: ?*?*anyopaque,
        sd: *?*anyopaque,
    ) callconv(.winapi) u32;
    extern "advapi32" fn GetAce(acl: *Acl, index: u32, ace: *?*anyopaque) callconv(.winapi) w.BOOL;
    extern "advapi32" fn EqualSid(a: *anyopaque, b: *anyopaque) callconv(.winapi) w.BOOL;
    extern "advapi32" fn IsWellKnownSid(sid: *anyopaque, kind: u32) callconv(.winapi) w.BOOL;
    extern "kernel32" fn LocalFree(mem: ?*anyopaque) callconv(.winapi) ?*anyopaque;

    fn verifyOwnerOnly(handle: w.HANDLE) Error!void {
        var owner: ?*anyopaque = null;
        var dacl: ?*Acl = null;
        var sd: ?*anyopaque = null;
        if (GetSecurityInfo(handle, 1, 5, &owner, null, &dacl, null, &sd) != 0) {
            return error.PermissionCheckUnavailable;
        }
        defer _ = LocalFree(sd);
        const owner_sid = owner orelse return error.InsecurePermissions;
        const acl = dacl orelse return error.InsecurePermissions;
        for (0..acl.count) |i| {
            var raw_ace: ?*anyopaque = null;
            if (!GetAce(acl, @intCast(i), &raw_ace).toBool()) return error.PermissionCheckUnavailable;
            const hdr: *const Header = @ptrCast(@alignCast(raw_ace.?));
            if (hdr.kind != ace_allowed) continue;
            const allowed: *const Allowed = @ptrCast(@alignCast(raw_ace.?));
            const sid: *anyopaque = @ptrCast(@constCast(&allowed.sid_start));
            if (!isAllowedSid(sid, owner_sid)) return error.InsecurePermissions;
        }
    }

    fn isAllowedSid(sid: *anyopaque, owner_sid: *anyopaque) bool {
        if (EqualSid(sid, owner_sid).toBool()) return true;
        if (IsWellKnownSid(sid, well_known_local_system).toBool()) return true;
        return IsWellKnownSid(sid, well_known_builtin_admins).toBool();
    }
};

test "posixCheck accepts owner-only 0600 and rejects group/other bits or foreign owner" {
    try posixCheck(1000, 1000, 0o100600);
    try posixCheck(1000, 1000, 0o100400);
    try std.testing.expectError(error.InsecurePermissions, posixCheck(1000, 1000, 0o100640));
    try std.testing.expectError(error.InsecurePermissions, posixCheck(1000, 1000, 0o100644));
    try std.testing.expectError(error.InsecurePermissions, posixCheck(1000, 1000, 0o100604));
    try std.testing.expectError(error.InsecurePermissions, posixCheck(1000, 1000, 0o100666));
    try std.testing.expectError(error.InsecurePermissions, posixCheck(0, 1000, 0o100600));
}

test "readOwnerOnlyTokenInDir loads 0600 secret and rejects loose permissions or empty content" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const perm: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    {
        var f = try tmp.dir.createFile(io, "good.tok", .{ .permissions = perm });
        defer f.close(io);
        try f.writeStreamingAll(io, "  super-secret-token\n");
    }
    if (builtin.os.tag != .windows) {
        const tok = try readOwnerOnlyTokenInDir(io, tmp.dir, std.testing.allocator, "good.tok");
        defer std.testing.allocator.free(tok);
        try std.testing.expectEqualStrings("super-secret-token", tok);

        {
            var loose = try tmp.dir.createFile(io, "loose.tok", .{ .permissions = .fromMode(0o644) });
            defer loose.close(io);
            try loose.setPermissions(io, .fromMode(0o644));
            try loose.writeStreamingAll(io, "secret\n");
        }
        try std.testing.expectError(
            error.InsecurePermissions,
            readOwnerOnlyTokenInDir(io, tmp.dir, std.testing.allocator, "loose.tok"),
        );

        {
            var empty = try tmp.dir.createFile(io, "empty.tok", .{ .permissions = .fromMode(0o600) });
            defer empty.close(io);
            try empty.writeStreamingAll(io, "   \n");
        }
        try std.testing.expectError(
            error.InvalidSecret,
            readOwnerOnlyTokenInDir(io, tmp.dir, std.testing.allocator, "empty.tok"),
        );
    }
}

test "readOwnerOnlyBytesInDir reads verified handle, rejects symlinks, and enforces max_bytes" {
    if (builtin.os.tag == .windows) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var f = try tmp.dir.createFile(io, "policy.json", .{ .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, "{\"tokens\":[]}");
    }
    const bytes = try readOwnerOnlyBytesInDir(io, tmp.dir, std.testing.allocator, "policy.json", 64);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("{\"tokens\":[]}", bytes);

    try std.testing.expectError(
        error.StreamTooLong,
        readOwnerOnlyBytesInDir(io, tmp.dir, std.testing.allocator, "policy.json", 4),
    );

    try tmp.dir.symLink(io, "policy.json", "policy.link", .{});
    const link_res = readOwnerOnlyBytesInDir(io, tmp.dir, std.testing.allocator, "policy.link", 64);
    try std.testing.expect(std.meta.isError(link_res));
}
