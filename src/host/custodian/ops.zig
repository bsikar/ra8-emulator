//! Stateless bench custodian wire operations over HTTP/HTTPS transport.
const std = @import("std");

const config = @import("config.zig");
const protocol = @import("protocol.zig");
const transport = @import("transport.zig");

pub const GrantInfo = struct {
    phase: []const u8,
    generation: u64,
    version: u64,
    expires_at_buf: [64]u8 = undefined,
    expires_at_len: usize = 0,
};

pub const HeartbeatOutcome = union(enum) {
    ok: u64,
    stale,
    retry,
};

pub fn checkBoardReady(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
) !u64 {
    var path_buf: [256]u8 = undefined;
    const path = try boardPath(&path_buf, board_id, "");
    var resp = try transport.send(allocator, io, cfg, .get, path, null);
    defer resp.deinit(allocator);
    if (resp.status == 404) return handleNotFoundOnStatus(allocator, resp.body);
    if (resp.status != 200) return error.CustodianUnavailable;
    const parsed = try protocol.parseJson(protocol.Snapshot, allocator, resp.body);
    defer parsed.deinit();
    const snap = parsed.value;
    if (!std.mem.eql(u8, snap.BoardID, board_id)) return error.CustodianUnavailable;
    if (protocol.isUnavailablePhase(snap.Phase)) return error.CustodianUnavailable;
    if (snap.Lease != null or !std.mem.eql(u8, snap.Phase, "ready")) return error.TargetBusy;
    return snap.Version;
}

pub fn submitTake(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    expected_version: u64,
    request_id: []const u8,
    lease_id: []const u8,
) !GrantInfo {
    var path_buf: [256]u8 = undefined;
    const path = try boardPath(&path_buf, board_id, "/take");
    const body = try protocol.encodeJsonAlloc(allocator, protocol.TakeRequest{
        .expected_version = expected_version,
        .request_id = request_id,
        .lease_id = lease_id,
        .class = cfg.class,
        .why = cfg.why,
        .duration_seconds = cfg.duration_seconds,
    });
    defer allocator.free(body);

    var resp = try transport.send(allocator, io, cfg, .post, path, body);
    defer resp.deinit(allocator);
    if (resp.status == 409) return mapTakeConflict(allocator, resp.body);
    if (resp.status != 200) return error.CustodianUnavailable;

    const parsed = try protocol.parseJson(protocol.CommandResponse, allocator, resp.body);
    defer parsed.deinit();
    const snap = parsed.value.snapshot;
    if (!std.mem.eql(u8, snap.BoardID, board_id)) return error.CustodianUnavailable;
    if (!protocol.isLiveLease(snap, lease_id, request_id)) {
        if (protocol.isWaiterQueued(snap, request_id, lease_id)) {
            cancelWaiterBestEffort(allocator, io, cfg, board_id, request_id, snap.Version);
        }
        return error.TargetBusy;
    }
    return extractGrant(snap);
}

pub fn waitForActiveGrant(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    request_id: []const u8,
    lease_id: []const u8,
) !GrantInfo {
    const deadline_ns = std.Io.Clock.awake.now(io).nanoseconds +
        @as(i96, cfg.grant_wait_ms) * std.time.ns_per_ms;
    var path_buf: [256]u8 = undefined;
    const path = try boardPath(&path_buf, board_id, "");
    while (std.Io.Clock.awake.now(io).nanoseconds < deadline_ns) {
        std.Io.sleep(io, .fromMilliseconds(cfg.poll_interval_ms), .awake) catch {
            return error.CustodianUnavailable;
        };
        if (try pollGrantOnce(allocator, io, cfg, path, board_id, request_id, lease_id)) |grant| {
            return grant;
        }
    }
    return error.CustodianUnavailable;
}

fn pollGrantOnce(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    path: []const u8,
    board_id: []const u8,
    request_id: []const u8,
    lease_id: []const u8,
) !?GrantInfo {
    var resp = try transport.send(allocator, io, cfg, .get, path, null);
    defer resp.deinit(allocator);
    if (resp.status != 200) return error.CustodianUnavailable;
    const parsed = try protocol.parseJson(protocol.Snapshot, allocator, resp.body);
    defer parsed.deinit();
    const snap = parsed.value;
    if (!std.mem.eql(u8, snap.BoardID, board_id)) return error.CustodianUnavailable;
    if (protocol.isUnavailablePhase(snap.Phase)) return error.CustodianUnavailable;
    if (!protocol.isLiveLease(snap, lease_id, request_id)) return error.CustodianUnavailable;
    if (std.mem.eql(u8, snap.Phase, "active")) return try extractGrant(snap);
    if (!std.mem.eql(u8, snap.Phase, "grant_pending")) return error.CustodianUnavailable;
    return null;
}

pub fn cancelWaiterBestEffort(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    request_id: []const u8,
    version: u64,
) void {
    var path_buf: [320]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/v1/boards/{s}/waiters/{s}/cancel", .{
        board_id,
        request_id,
    }) catch return;
    const body = protocol.encodeJsonAlloc(allocator, protocol.VersionRequest{
        .expected_version = version,
    }) catch return;
    defer allocator.free(body);
    var resp = transport.send(allocator, io, cfg, .post, path, body) catch return;
    resp.deinit(allocator);
}

pub fn readVersionForLease(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    lease_id: []const u8,
    generation: u64,
    allow_yielding: bool,
) !u64 {
    var path_buf: [256]u8 = undefined;
    const path = try boardPath(&path_buf, board_id, "");
    var resp = try transport.send(allocator, io, cfg, .get, path, null);
    defer resp.deinit(allocator);
    if (resp.status != 200) return error.CustodianUnavailable;
    const parsed = try protocol.parseJson(protocol.Snapshot, allocator, resp.body);
    defer parsed.deinit();
    const snap = parsed.value;
    if (!std.mem.eql(u8, snap.BoardID, board_id)) return error.CustodianUnavailable;
    if (protocol.isUnavailablePhase(snap.Phase)) return error.CustodianUnavailable;
    const lease = snap.Lease orelse return error.StaleLease;
    if (!std.mem.eql(u8, lease.ID, lease_id) or lease.Generation != generation) return error.StaleLease;
    if (std.mem.eql(u8, snap.Phase, "active")) return snap.Version;
    if (protocol.isReleasablePhase(snap.Phase)) {
        return if (allow_yielding) snap.Version else error.YieldRequested;
    }
    return error.StaleLease;
}

pub fn sendHeartbeat(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    lease_id: []const u8,
    expected_version: u64,
    generation: u64,
) !HeartbeatOutcome {
    var path_buf: [320]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/v1/boards/{s}/leases/{s}/heartbeat", .{
        board_id,
        lease_id,
    }) catch return error.CustodianUnavailable;
    const body = try protocol.encodeJsonAlloc(allocator, protocol.HeartbeatRequest{
        .expected_version = expected_version,
        .generation = generation,
    });
    defer allocator.free(body);

    var resp = try transport.send(allocator, io, cfg, .post, path, body);
    defer resp.deinit(allocator);
    if (resp.status == 409) return classifyHeartbeatConflict(allocator, resp.body);
    if (resp.status != 200) return error.CustodianUnavailable;

    const parsed = try protocol.parseJson(protocol.HeartbeatResponse, allocator, resp.body);
    defer parsed.deinit();
    const snap = parsed.value.snapshot;
    if (!std.mem.eql(u8, snap.BoardID, board_id)) return error.CustodianUnavailable;
    const lease = snap.Lease orelse return .stale;
    if (!std.mem.eql(u8, lease.ID, lease_id) or lease.Generation != generation) return .stale;
    if (!std.mem.eql(u8, snap.Phase, "active")) return .stale;
    return .{ .ok = snap.Version };
}

pub fn requestReleaseChallenge(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    expected_version: u64,
) ![]u8 {
    var path_buf: [256]u8 = undefined;
    const path = try boardPath(&path_buf, board_id, "/neutral-challenge");
    const body = try protocol.encodeJsonAlloc(allocator, protocol.ChallengeRequest{
        .expected_version = expected_version,
        .purpose = "release",
    });
    defer allocator.free(body);

    var resp = try transport.send(allocator, io, cfg, .post, path, body);
    errdefer resp.deinit(allocator);
    if (resp.status == 409 and isVersionConflict(allocator, resp.body)) {
        resp.deinit(allocator);
        return error.VersionConflict;
    }
    if (resp.status != 201 and resp.status != 200) return error.CustodianUnavailable;
    return resp.body;
}

pub fn submitFree(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: config.Config,
    board_id: []const u8,
    expected_version: u64,
    lease_id: []const u8,
    generation: u64,
    challenge_id: []const u8,
    receipt: []const u8,
) !void {
    if (!protocol.validBoardId(board_id) or !protocol.validBoardId(lease_id)) {
        return error.CustodianUnavailable;
    }
    const receipt_b64 = try protocol.encodeBase64Alloc(allocator, receipt);
    defer allocator.free(receipt_b64);
    var path_buf: [320]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/v1/boards/{s}/leases/{s}/free", .{
        board_id,
        lease_id,
    }) catch return error.CustodianUnavailable;
    const body = try protocol.encodeJsonAlloc(allocator, protocol.FreeRequest{
        .expected_version = expected_version,
        .generation = generation,
        .challenge_id = challenge_id,
        .receipt = receipt_b64,
    });
    defer allocator.free(body);
    var resp = try transport.send(allocator, io, cfg, .post, path, body);
    defer resp.deinit(allocator);
    if (resp.status == 409 and isVersionConflict(allocator, resp.body)) return error.VersionConflict;
    if (resp.status != 200) return error.CustodianUnavailable;
}

pub fn validateChallenge(
    ch: protocol.NeutralChallenge,
    board_id: []const u8,
    lease_id: []const u8,
    generation: u64,
    expected_version: u64,
) !void {
    if (!protocol.validUuidV7(ch.id) or !std.mem.eql(u8, ch.board_id, board_id)) {
        return error.CustodianUnavailable;
    }
    if (!std.mem.eql(u8, ch.purpose, "release")) return error.CustodianUnavailable;
    if (!std.mem.eql(u8, ch.lease_id, lease_id) or ch.generation != generation) {
        return error.CustodianUnavailable;
    }
    if (ch.snapshot_version != expected_version or ch.nonce.len == 0 or
        ch.fixture_revision.len == 0 or ch.profile_sha256.len == 0)
    {
        return error.CustodianUnavailable;
    }
}

fn extractGrant(snap: protocol.Snapshot) !GrantInfo {
    const lease = snap.Lease orelse return error.CustodianUnavailable;
    if (lease.Generation == 0 or lease.ExpiresAt.len == 0 or lease.ExpiresAt.len > 64) {
        return error.CustodianUnavailable;
    }
    const is_active = std.mem.eql(u8, snap.Phase, "active");
    const is_pending = std.mem.eql(u8, snap.Phase, "grant_pending");
    if (!is_active and !is_pending) return error.CustodianUnavailable;
    var info: GrantInfo = .{
        .phase = if (is_active) "active" else "grant_pending",
        .generation = lease.Generation,
        .version = snap.Version,
        .expires_at_len = lease.ExpiresAt.len,
    };
    @memcpy(info.expires_at_buf[0..lease.ExpiresAt.len], lease.ExpiresAt);
    return info;
}

fn handleNotFoundOnStatus(allocator: std.mem.Allocator, body: []const u8) !u64 {
    const parsed = protocol.parseProblem(allocator, body) orelse return error.CustodianUnavailable;
    defer parsed.deinit();
    if (std.mem.eql(u8, parsed.value.code, "not_found")) return 0;
    return error.CustodianUnavailable;
}

fn mapTakeConflict(allocator: std.mem.Allocator, body: []const u8) error{ TargetBusy, CustodianUnavailable } {
    const parsed = protocol.parseProblem(allocator, body) orelse return error.TargetBusy;
    defer parsed.deinit();
    if (std.mem.eql(u8, parsed.value.code, "recovery_required")) return error.CustodianUnavailable;
    return error.TargetBusy;
}

fn isVersionConflict(allocator: std.mem.Allocator, body: []const u8) bool {
    const parsed = protocol.parseProblem(allocator, body) orelse return false;
    defer parsed.deinit();
    return std.mem.eql(u8, parsed.value.code, "conflict");
}

fn classifyHeartbeatConflict(allocator: std.mem.Allocator, body: []const u8) HeartbeatOutcome {
    return if (isVersionConflict(allocator, body)) .retry else .stale;
}

fn boardPath(buf: []u8, board_id: []const u8, suffix: []const u8) ![]const u8 {
    if (!protocol.validBoardId(board_id)) return error.CustodianUnavailable;
    return std.fmt.bufPrint(buf, "/v1/boards/{s}{s}", .{ board_id, suffix }) catch
        return error.CustodianUnavailable;
}

test "custodian ops reject dot-segment traversal in board_id and lease_id before HTTP" {
    var buf: [256]u8 = undefined;
    try std.testing.expectError(error.CustodianUnavailable, boardPath(&buf, "..", "/take"));
    try std.testing.expectError(error.CustodianUnavailable, boardPath(&buf, ".", ""));
    const cfg: config.Config = .{ .url = "http://127.0.0.1:1" };
    try std.testing.expectError(
        error.CustodianUnavailable,
        submitFree(std.testing.allocator, std.testing.io, cfg, "ek-ra8d2", 1, "../admin", 1, "c", "r"),
    );
}
