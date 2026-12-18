//! Each side checks every frame of one native move against what it already
//! holds itself. A frame that is forged, stale, replayed from another
//! exchange, missing a field or naming another root is refused, and a peer
//! refusing a frame renames nothing.
const std = @import("std");

const name = @import("../name.zig");
const wire = @import("wire.zig");

/// What the caller sent: the frames the peer echoes must name all of it.
pub const Sent = struct { nonce: name.Id, operation: name.Id, proof: wire.Proof };

/// What the peer proved through its own pinned handles: the durable intent's
/// nonce and names, both roots as that intent recorded them, and the digests
/// of the bytes it read.
pub const Proved = struct {
    nonce: name.Id,
    from: []const u8,
    to: []const u8,
    source: []const u8,
    target: []const u8,
    proof: wire.Proof,
};

/// Peer, before it pins anything the request names.
pub fn frame(request: wire.Request) !void {
    if (request.version != wire.version or
        !name.isId(&request.nonce) or
        !name.isId(&request.operation)) return error.BadFrame;
    try (wire.Bounds{ .ready = request.ready_ms, .commit = request.commit_ms, .drain = request.drain_ms }).check();
    _ = try name.component(request.from);
    _ = try name.component(request.to);
}

/// Peer, once pinned: the request names exactly the intent it proved.
pub fn bound(request: wire.Request, proved: Proved) !void {
    if (!std.mem.eql(u8, &request.nonce, &proved.nonce) or
        !std.mem.eql(u8, request.from, proved.from) or
        !std.mem.eql(u8, request.to, proved.to)) return error.IdentityConflict;
    if (!std.mem.eql(u8, request.source.path, proved.source) or
        !std.mem.eql(u8, request.target.path, proved.target)) return error.IdentityConflict;
    if (!std.meta.eql(request.proof, proved.proof)) return error.IdentityConflict;
}

/// Peer: a COMMIT is honored only for this request's own exchange and proof.
pub fn commit(request: wire.Request, value: wire.Commit) !void {
    if (value.version != wire.version or
        !std.mem.eql(u8, &request.nonce, &value.nonce) or
        !std.mem.eql(u8, &request.operation, &value.operation) or
        !std.meta.eql(request.proof, value.proof)) return error.BadFrame;
    if (!value.commit) return error.Aborted;
}

/// Caller: a reply belongs to the exchange it sent and the phase it awaits.
pub fn reply(sent: Sent, value: wire.Reply, phase: wire.Phase) !void {
    if (value.version != wire.version or
        value.phase != phase or
        value.pid == 0 or
        value.birth == 0) return error.BadFrame;
    if (!std.mem.eql(u8, &sent.nonce, &value.nonce) or
        !std.mem.eql(u8, &sent.operation, &value.operation) or
        !std.meta.eql(sent.proof, value.proof)) return error.BadFrame;
    if (phase != .done and value.status != .success) return error.BadFrame;
}

/// Caller: the done reply comes from the same peer over the same pins.
pub fn pair(ready: wire.Reply, done: wire.Reply) !void {
    if (done.pid != ready.pid or
        done.birth != ready.birth or
        done.source_inode != ready.source_inode or
        done.source_root != ready.source_root or
        done.target_root != ready.target_root) return error.BadFrame;
}

const verify = @This();
const Id = name.Id;

const nonce: Id = @splat('a');
const operation: Id = @splat('b');
const earlier: Id = @splat('c');
const proof: wire.Proof = .{ .anchor = @splat('1'), .note = @splat('2') };
/// The same note under an anchor that has since gained its COMMIT flag.
const stale: wire.Proof = .{ .anchor = @splat('3'), .note = @splat('2') };

fn test_request() wire.Request {
    return .{
        .version = wire.version,
        .nonce = nonce,
        .operation = operation,
        .proof = proof,
        .source = .{
            .path = "C:\\cache",
            .marker = "m",
        },
        .target = .{
            .path = "D:\\kept",
            .marker = "m",
        },
        .from = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .to = "trash-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        .ready_ms = 10_000,
        .commit_ms = 5_000,
        .drain_ms = 5_000,
    };
}

fn test_proved() verify.Proved {
    const value = test_request();
    return .{
        .nonce = nonce,
        .from = value.from,
        .to = value.to,
        .source = value.source.path,
        .target = value.target.path,
        .proof = proof,
    };
}

fn test_reply(phase: wire.Phase) wire.Reply {
    return .{
        .version = wire.version,
        .nonce = nonce,
        .operation = operation,
        .proof = proof,
        .phase = phase,
        .pid = 4321,
        .birth = 133_000_000_000_000_000,
        .source_inode = 7,
        .source_root = 8,
        .target_root = 9,
    };
}

fn test_commit() wire.Commit {
    return .{ .version = wire.version, .nonce = nonce, .operation = operation, .proof = proof, .commit = true };
}

const test_sent: verify.Sent = .{ .nonce = nonce, .operation = operation, .proof = proof };

test "a peer refuses a test_request frame of another version, a bad id, unbounded phases or a path" {
    try verify.frame(test_request());
    var bad = test_request();
    bad.version = 2;
    try std.testing.expectError(error.BadFrame, verify.frame(bad));
    bad = test_request();
    bad.nonce = @splat('Z');
    try std.testing.expectError(error.BadFrame, verify.frame(bad));
    bad = test_request();
    bad.operation = @splat('Z');
    try std.testing.expectError(error.BadFrame, verify.frame(bad));
    for ([_][3]u32{
        .{ 0, 5_000, 5_000 },
        .{ 10_000, 0, 5_000 },
        .{ 10_000, 5_000, 0 },
        .{ 30_000, 20_000, 20_000 },
    }) |ms| {
        bad = test_request();
        bad.ready_ms, bad.commit_ms, bad.drain_ms = ms;
        try std.testing.expectError(error.BadBounds, verify.frame(bad));
    }
    for ([_][]const u8{ "..", "a/b", "C:\\x", "" }) |path| {
        bad = test_request();
        bad.to = path;
        try std.testing.expectError(error.BadName, verify.frame(bad));
    }
}

test "a peer refuses a test_request that names anything but the intent it test_proved" {
    try verify.bound(test_request(), test_proved());
    var bad = test_request();
    bad.nonce = earlier;
    try std.testing.expectError(error.IdentityConflict, verify.bound(bad, test_proved()));
    bad = test_request();
    bad.from = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    try std.testing.expectError(error.IdentityConflict, verify.bound(bad, test_proved()));
    bad = test_request();
    bad.to = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expectError(error.IdentityConflict, verify.bound(bad, test_proved()));
    bad = test_request();
    bad.source.path = "C:\\other";
    try std.testing.expectError(error.IdentityConflict, verify.bound(bad, test_proved()));
    bad = test_request();
    bad.target.path = "C:\\cache";
    try std.testing.expectError(error.IdentityConflict, verify.bound(bad, test_proved()));
    bad = test_request();
    bad.proof = stale;
    try std.testing.expectError(error.IdentityConflict, verify.bound(bad, test_proved()));
    bad = test_request();
    bad.proof.note = @splat('f');
    try std.testing.expectError(error.IdentityConflict, verify.bound(bad, test_proved()));
}

test "a peer honors only its own exchange's COMMIT" {
    try verify.commit(test_request(), test_commit());
    var bad = test_commit();
    bad.operation = earlier;
    try std.testing.expectError(error.BadFrame, verify.commit(test_request(), bad));
    bad = test_commit();
    bad.nonce = earlier;
    try std.testing.expectError(error.BadFrame, verify.commit(test_request(), bad));
    bad = test_commit();
    bad.proof = stale;
    try std.testing.expectError(error.BadFrame, verify.commit(test_request(), bad));
    bad = test_commit();
    bad.version = 2;
    try std.testing.expectError(error.BadFrame, verify.commit(test_request(), bad));
    bad = test_commit();
    bad.commit = false;
    try std.testing.expectError(error.Aborted, verify.commit(test_request(), bad));
}

test "a caller refuses a test_reply from another exchange, phase or unnamed peer" {
    try verify.reply(test_sent, test_reply(.bound), .bound);
    try verify.reply(test_sent, test_reply(.done), .done);
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, test_reply(.done), .bound));
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, test_reply(.starting), .bound));
    var bad = test_reply(.bound);
    bad.operation = earlier;
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, bad, .bound));
    bad = test_reply(.bound);
    bad.nonce = earlier;
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, bad, .bound));
    bad = test_reply(.bound);
    bad.proof = stale;
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, bad, .bound));
    bad = test_reply(.bound);
    bad.pid = 0;
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, bad, .bound));
    bad = test_reply(.bound);
    bad.birth = 0;
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, bad, .bound));
    bad = test_reply(.bound);
    bad.version = 2;
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, bad, .bound));
    bad = test_reply(.bound);
    bad.status = .refused;
    try std.testing.expectError(error.BadFrame, verify.reply(test_sent, bad, .bound));
}

test "a done test_reply from another peer or over other pins is refused" {
    try verify.pair(test_reply(.bound), test_reply(.done));
    var bad = test_reply(.done);
    bad.pid += 1;
    try std.testing.expectError(error.BadFrame, verify.pair(test_reply(.bound), bad));
    bad = test_reply(.done);
    bad.birth += 1;
    try std.testing.expectError(error.BadFrame, verify.pair(test_reply(.bound), bad));
    bad = test_reply(.done);
    bad.source_inode += 1;
    try std.testing.expectError(error.BadFrame, verify.pair(test_reply(.bound), bad));
    bad = test_reply(.done);
    bad.source_root += 1;
    try std.testing.expectError(error.BadFrame, verify.pair(test_reply(.bound), bad));
    bad = test_reply(.done);
    bad.target_root += 1;
    try std.testing.expectError(error.BadFrame, verify.pair(test_reply(.bound), bad));
}

test "replayed test_commit or test_reply from an earlier exchange or mismatched root is refused" {
    const old_req = test_request();
    var new_req = test_request();
    new_req.nonce = @splat('d');
    new_req.operation = @splat('e');
    new_req.proof = .{ .anchor = @splat('8'), .note = @splat('9') };
    const new_sent: verify.Sent = .{ .nonce = new_req.nonce, .operation = new_req.operation, .proof = new_req.proof };

    // Replaying an authentic COMMIT or Reply from old_req into new_req is refused.
    try verify.commit(old_req, test_commit());
    try std.testing.expectError(error.BadFrame, verify.commit(new_req, test_commit()));
    try verify.reply(test_sent, test_reply(.bound), .bound);
    try std.testing.expectError(error.BadFrame, verify.reply(new_sent, test_reply(.bound), .bound));

    // A test_request whose test_proved root paths swapped source and target is refused.
    var swapped = test_proved();
    swapped.source = "D:\\kept";
    swapped.target = "C:\\cache";
    try std.testing.expectError(error.IdentityConflict, verify.bound(test_request(), swapped));
}
