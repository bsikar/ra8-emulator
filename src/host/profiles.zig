//! Connection profiles for `ctl --host NAME` (RA8EMU-196): a hosts file
//! with one profile per line, where `#` starts a comment.
//!
//!   local NAME
//!   ssh NAME DESTINATION [emulator=PATH] [cache=DIR] [ssh=PROGRAM]
//!
//! The file is `--hosts FILE`, else $RA8_HOSTS, else
//! $HOME/.config/ra8_emulator/hosts.
const std = @import("std");

/// Largest hosts file read.
const max_file = 64 * 1024;

pub const Ssh = struct {
    /// What ssh is given as the host: `user@box`, or an alias from ~/.ssh/config.
    destination: []const u8,
    /// The emulator on the remote, found on its PATH unless given.
    emulator: []const u8 = "ra8_emulator",
    /// Where the remote keeps images by content hash: absolute, or relative
    /// to the remote home.
    cache: []const u8 = ".cache/ra8_emulator/images",
    /// The ssh program to run.
    program: []const u8 = "ssh",
};

pub const Profile = union(enum) { local, ssh: Ssh };

const Words = std.mem.TokenIterator(u8, .any);

fn hasControlByte(text: []const u8) bool {
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return true;
    }
    return false;
}

/// The profile called `name` in the hosts file `text`.
pub fn find(text: []const u8, name: []const u8) !Profile {
    if (name.len == 0) return error.UnknownHost;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const cut = std.mem.indexOfScalar(u8, raw, '#') orelse raw.len;
        var words = std.mem.tokenizeAny(u8, raw[0..cut], " \t\r");
        const kind = words.next() orelse continue;
        const named = words.next() orelse return error.BadHostsLine;
        if (std.mem.eql(u8, named, name)) return profile(kind, &words);
    }
    return error.UnknownHost;
}

fn profile(kind: []const u8, words: *Words) !Profile {
    if (std.mem.eql(u8, kind, "local")) return if (words.next() == null) .local else error.BadHostsLine;
    if (!std.mem.eql(u8, kind, "ssh")) return error.BadHostsLine;
    const dest = words.next() orelse return error.BadHostsLine;
    if (dest.len == 0 or dest[0] == '-' or hasControlByte(dest)) return error.BadHostsLine;
    var ssh: Ssh = .{ .destination = dest };
    while (words.next()) |word| {
        try applyOption(&ssh, word);
    }
    return .{ .ssh = ssh };
}

fn applyOption(ssh: *Ssh, word: []const u8) !void {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return error.BadHostsLine;
    const key = word[0..eq];
    const value = word[eq + 1 ..];
    if (value.len == 0 or hasControlByte(value)) return error.BadHostsLine;
    if (std.mem.eql(u8, key, "emulator")) {
        ssh.emulator = value;
    } else if (std.mem.eql(u8, key, "cache")) {
        ssh.cache = value;
    } else if (std.mem.eql(u8, key, "ssh")) {
        ssh.program = value;
    } else return error.BadHostsLine;
}

/// The hosts file to read: `given`, else $RA8_HOSTS, else the one under $HOME.
pub fn path(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, given: ?[]const u8) ![]const u8 {
    if (given) |file| if (file.len != 0) return file;
    if (env.get("RA8_HOSTS")) |file| if (file.len != 0) return file;
    const home = env.get("HOME") orelse return error.NoHostsFile;
    if (home.len == 0) return error.NoHostsFile;
    return std.fs.path.join(allocator, &.{ home, ".config", "ra8_emulator", "hosts" });
}

/// Read the hosts file and return the profile called `name`. Slices point
/// into memory from `allocator`, which ctl runs as an arena.
pub fn load(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    given: ?[]const u8,
    name: []const u8,
) !Profile {
    const file = try path(allocator, env, given);
    const text = std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .limited(max_file)) catch return error.NoHostsFile;
    return find(text, name);
}

test "profiles find parses local and ssh entries with comments and optional fields" {
    const text =
        \\# bench hosts
        \\local desk # local runner
        \\ssh lab box.example.invalid emulator=/opt/ra8 cache=/var/cache/ra8 ssh=autossh
        \\ssh simple host.example.invalid
    ;
    try std.testing.expectEqual(Profile.local, try find(text, "desk"));
    const lab = (try find(text, "lab")).ssh;
    try std.testing.expectEqualStrings("box.example.invalid", lab.destination);
    try std.testing.expectEqualStrings("/opt/ra8", lab.emulator);
    try std.testing.expectEqualStrings("/var/cache/ra8", lab.cache);
    try std.testing.expectEqualStrings("autossh", lab.program);

    const simple = (try find(text, "simple")).ssh;
    try std.testing.expectEqualStrings("ra8_emulator", simple.emulator);
    try std.testing.expectEqualStrings("ssh", simple.program);
    try std.testing.expectError(error.UnknownHost, find(text, "missing"));
    try std.testing.expectError(error.UnknownHost, find(text, ""));
}

test "profiles find rejects ssh option injection and malformed hosts lines" {
    try std.testing.expectError(error.BadHostsLine, find("ssh bad -oProxyCommand=sh", "bad"));
    try std.testing.expectError(error.BadHostsLine, find("ssh bad host.example.invalid emulator=a\x00b", "bad"));
    try std.testing.expectError(error.BadHostsLine, find("local desk extra", "desk"));
    try std.testing.expectError(error.BadHostsLine, find("ssh bare", "bare"));
    try std.testing.expectError(error.BadHostsLine, find("ssh box h.example.invalid unknown=1", "box"));
    try std.testing.expectError(error.BadHostsLine, find("ssh box h.example.invalid emulator=", "box"));
    try std.testing.expectError(error.BadHostsLine, find("ssh box h.example.invalid noequals", "box"));
    try std.testing.expectError(error.BadHostsLine, find("telnet box h.example.invalid", "box"));
    try std.testing.expectError(error.BadHostsLine, find("orphan", "box"));
}

test "profiles path and load enforce precedence, empty-env fallback, and file size cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var env: std.process.Environ.Map = .init(alloc);
    try std.testing.expectError(error.NoHostsFile, path(alloc, &env, null));
    try env.put("HOME", "");
    try std.testing.expectError(error.NoHostsFile, path(alloc, &env, null));
    try env.put("HOME", "/tmp/ra8-home");
    try env.put("RA8_HOSTS", "");
    const home_path = try path(alloc, &env, null);
    try std.testing.expect(std.mem.endsWith(u8, home_path, "hosts"));
    try env.put("RA8_HOSTS", "/tmp/custom-hosts");
    try std.testing.expectEqualStrings("/tmp/custom-hosts", try path(alloc, &env, null));
    try std.testing.expectEqualStrings("/tmp/cli-hosts", try path(alloc, &env, "/tmp/cli-hosts"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    const ok_file = try std.fs.path.join(alloc, &.{ root, "hosts" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "hosts", .data = "local bench\n" });
    try std.testing.expectEqual(Profile.local, try load(alloc, std.testing.io, &env, ok_file, "bench"));

    const big_file = try std.fs.path.join(alloc, &.{ root, "big" });
    const huge = try alloc.alloc(u8, max_file + 16);
    @memset(huge, ' ');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "big", .data = huge });
    try std.testing.expectError(error.NoHostsFile, load(alloc, std.testing.io, &env, big_file, "bench"));
}
