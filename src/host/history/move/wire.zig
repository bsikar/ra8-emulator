//! Bounded anonymous-pipe protocol for one native directory move.
const std = @import("std");

const Deadline = @import("deadline.zig").Deadline;
const name = @import("../name.zig");
const pipe_pair = @import("../../pipe_pair.zig");

pub const version = 3;
pub const max_bytes = 32768;
/// One request frame and one COMMIT frame, the most a caller ever writes.
pub const pipe_bytes = max_bytes + 4 + 512 + 4;
/// Milliseconds. Every phase is a ceiling inside one admission that starts
/// before the proxy is spawned and is never reset: `ready` to the bound
/// reply, `commit` the peer's own window from that reply to an honored
/// COMMIT, `drain` after it for the done reply, `reap` for the proxy to
/// exit and `settle` for the caller's own verdict. The admission is their
/// sum, with no grace on top.
pub const Bounds = struct {
    ready: u32 = 10_000,
    commit: u32 = 5_000,
    drain: u32 = 5_000,
    reap: u32 = 2_000,
    settle: u32 = 2_000,
    /// The longest admission a caller may configure.
    pub const limit = 60_000;

    pub fn check(self: Bounds) !void {
        for ([_]u32{ self.ready, self.commit, self.drain, self.reap, self.settle }) |ms| if (ms == 0 or
            ms > limit) return error.BadBounds;
        if (self.total() > limit) return error.BadBounds;
    }

    pub fn total(self: Bounds) u64 {
        return @as(u64, self.ready) + self.commit + self.drain + self.reap + self.settle;
    }
};
/// Lowercase hex SHA-256 of one durable intent name's exact bytes.
pub const Digest = [64]u8;
/// The anchor and the note as both sides read them through their own handles.
pub const Proof = struct { anchor: Digest, note: Digest };
pub const Root = struct { path: []const u8, marker: []const u8 };
/// `nonce` names the durable intent and `operation` this one exchange, so a
/// frame from an earlier exchange of the same intent is never honored.
pub const Request = struct {
    version: u32,
    nonce: name.Id,
    operation: name.Id,
    proof: Proof,
    source: Root,
    target: Root,
    from: []const u8,
    to: []const u8,
    ready_ms: u32,
    commit_ms: u32,
    drain_ms: u32,
};
pub const Phase = enum { starting, bound, done };
pub const Status = enum { success, collision, cross_device, refused, expired };
/// `pid` and `birth` are the peer's own report. They are compared between
/// its two replies and shown to observers; they never authorize a signal.
pub const Reply = struct {
    version: u32,
    nonce: name.Id,
    operation: name.Id,
    proof: Proof,
    phase: Phase,
    pid: u32,
    birth: u64,
    source_inode: u64,
    source_root: u64,
    target_root: u64,
    status: Status = .success,
};
pub const Commit = struct { version: u32, nonce: name.Id, operation: name.Id, proof: Proof, commit: bool };

pub fn digest(bytes: []const u8) Digest {
    var raw: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &raw, .{});
    return std.fmt.bytesToHex(raw, .lower);
}

pub fn write(allocator: std.mem.Allocator, io: std.Io, stream: std.Io.File, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    if (bytes.len == 0 or bytes.len > max_bytes) return error.BadFrame;
    var prefix: [4]u8 = undefined;
    std.mem.writeInt(u32, &prefix, @intCast(bytes.len), .little);
    try stream.writeStreamingAll(io, &prefix);
    try stream.writeStreamingAll(io, bytes);
}

/// A null deadline waits for as long as the writer takes.
pub fn read(
    comptime T: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    stream: std.Io.File,
    deadline: ?Deadline,
) !std.json.Parsed(T) {
    var prefix: [4]u8 = undefined;
    try exact(io, stream, &prefix, deadline);
    const size = std.mem.readInt(u32, &prefix, .little);
    if (size == 0 or size > max_bytes) return error.BadFrame;
    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    try exact(io, stream, bytes, deadline);
    return std.json.parseFromSlice(T, allocator, bytes, .{ .allocate = .alloc_always });
}

fn exact(io: std.Io, stream: std.Io.File, bytes: []u8, deadline: ?Deadline) !void {
    var used: usize = 0;
    while (used < bytes.len) {
        if (deadline) |bound| try bound.readable(io, stream);
        const count = try stream.readStreaming(io, &.{bytes[used..]});
        if (count == 0) return error.EndOfStream;
        used += count;
    }
}

pub fn windowsPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len < 7 or
        !std.mem.startsWith(u8, path, "/mnt/") or
        path[5] < 'a' or
        path[5] > 'z' or
        path[6] != '/') return error.UnsupportedRoot;
    const result = try allocator.alloc(u8, path.len - 4);
    result[0] = std.ascii.toUpper(path[5]);
    result[1] = ':';
    for (path[6..], 2..) |c, i| {
        result[i] = if (c == '/') '\\' else c;
    }
    return result;
}

const wire = @This();

test "native move translation permits only local drive roots" {
    const path = try wire.windowsPath(std.testing.allocator, "/mnt/c/Users/owner/cache");
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("C:\\Users\\owner\\cache", path);
    for ([_][]const u8{ "/tmp/cache", "/mnt/c", "/mnt/cc/cache", "C:\\cache", "/mnt/C/cache" }) |bad| {
        try std.testing.expectError(error.UnsupportedRoot, wire.windowsPath(std.testing.allocator, bad));
    }
}

test "native pipe framing rejects oversized and truncated frames before parsing" {
    for ([_][]const u8{ &.{ 255, 255, 255, 255 }, &.{ 4, 0, 0, 0, '{' } }) |bytes| {
        const ends = try pipe_pair.create(.{});
        const input: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
        const output: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
        defer input.close(std.testing.io);
        try output.writeStreamingAll(std.testing.io, bytes);
        output.close(std.testing.io);
        const result = wire.read(wire.Commit, std.testing.allocator, std.testing.io, input, null);
        try std.testing.expectError(if (bytes.len == 4) error.BadFrame else error.EndOfStream, result);
    }
}

test "native frame roundtrip preserves nonce, operation, proof and commit decision" {
    const ends = try pipe_pair.create(.{});
    const input: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    const output: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
    defer input.close(std.testing.io);
    defer output.close(std.testing.io);
    const nonce: name.Id = @splat('a');
    const proof: wire.Proof = .{ .anchor = wire.digest("anchor"), .note = wire.digest("note") };
    try wire.write(
        std.testing.allocator,
        std.testing.io,
        output,
        wire.Commit{
            .version = wire.version,
            .nonce = nonce,
            .operation = @splat('b'),
            .proof = proof,
            .commit = false,
        },
    );
    const parsed = try wire.read(wire.Commit, std.testing.allocator, std.testing.io, input, null);
    defer parsed.deinit();
    try std.testing.expectEqualStrings(&nonce, &parsed.value.nonce);
    try std.testing.expectEqualStrings(&@as(name.Id, @splat('b')), &parsed.value.operation);
    try std.testing.expect(std.meta.eql(proof, parsed.value.proof));
    try std.testing.expect(!parsed.value.commit);
}

test "protocol bounds are finite, nonzero and fit one pipe" {
    try (wire.Bounds{}).check();
    try std.testing.expectEqual(@as(u32, 3), wire.version);
    try std.testing.expect(wire.pipe_bytes <= 65536);
    for ([_]wire.Bounds{
        .{ .ready = 0 },
        .{ .commit = 0 },
        .{ .drain = wire.Bounds.limit + 1 },
        .{ .reap = 0 },
        .{ .settle = 0 },
    }) |bad| {
        try std.testing.expectError(error.BadBounds, bad.check());
    }
}

test "the default phases are the experimental targets and fill one admission with no grace" {
    const bounds: wire.Bounds = .{};
    try std.testing.expectEqual(
        [5]u32{
            10_000,
            5_000,
            5_000,
            2_000,
            2_000,
        },
        [5]u32{
            bounds.ready,
            bounds.commit,
            bounds.drain,
            bounds.reap,
            bounds.settle,
        },
    );
    try std.testing.expectEqual(@as(u64, 24_000), bounds.total());
    const wide: wire.Bounds = .{ .ready = 20_000, .commit = 20_000, .drain = 20_000 };
    try std.testing.expect(wide.total() > wire.Bounds.limit);
    try std.testing.expectError(error.BadBounds, wide.check());
}

test "a frame missing a field, carrying an unknown one or a short digest is refused" {
    const ends = try pipe_pair.create(.{});
    const input: std.Io.File = .{ .handle = ends[0], .flags = .{ .nonblocking = false } };
    const output: std.Io.File = .{ .handle = ends[1], .flags = .{ .nonblocking = false } };
    defer input.close(std.testing.io);
    defer output.close(std.testing.io);
    const hex: [64]u8 = @splat('0');
    const id: [32]u8 = @splat('a');
    const head = "{\"version\":3,\"nonce\":\"" ++ id ++ "\",\"operation\":\"" ++ id ++ "\"";
    const frames = [_][]const u8{
        head ++ ",\"commit\":true}",
        head ++ ",\"proof\":{\"anchor\":\"" ++ hex ++ "\",\"note\":\"" ++ hex ++ "\"},\"commit\":true,\"pid\":1}",
        head ++ ",\"proof\":{\"anchor\":\"00\",\"note\":\"" ++ hex ++ "\"},\"commit\":true}",
    };
    for (frames) |text| {
        var prefix: [4]u8 = undefined;
        std.mem.writeInt(u32, &prefix, @intCast(text.len), .little);
        try output.writeStreamingAll(std.testing.io, &prefix);
        try output.writeStreamingAll(std.testing.io, text);
        if (wire.read(wire.Commit, std.testing.allocator, std.testing.io, input, null)) |parsed| {
            parsed.deinit();
            return error.TestUnexpectedResult;
        } else |_| {}
    }
    // The same head with a whole proof is a valid frame.
    const whole = head ++ ",\"proof\":{\"anchor\":\"" ++ hex ++ "\",\"note\":\"" ++ hex ++ "\"},\"commit\":true}";
    var prefix: [4]u8 = undefined;
    std.mem.writeInt(u32, &prefix, whole.len, .little);
    try output.writeStreamingAll(std.testing.io, &prefix);
    try output.writeStreamingAll(std.testing.io, whole);
    const parsed = try wire.read(wire.Commit, std.testing.allocator, std.testing.io, input, null);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.commit);
}

test "a digest is the lowercase hex SHA-256 of the exact bytes" {
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &wire.digest("abc"),
    );
    try std.testing.expect(!std.mem.eql(u8, &wire.digest("anchor"), &wire.digest("anchor\nCOMMIT\n")));
}
