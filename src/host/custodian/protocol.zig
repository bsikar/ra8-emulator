//! Wire types, UUIDv7 generation, and JSON codecs matching the bench custodian API.
const std = @import("std");

pub const max_board_id_len: usize = 128;
pub const max_receipt_bytes: usize = 65536;

pub const TakeRequest = struct {
    expected_version: u64,
    request_id: []const u8,
    lease_id: []const u8,
    class: []const u8,
    why: []const u8,
    duration_seconds: i64,
};

pub const VersionRequest = struct {
    expected_version: u64,
};

pub const HeartbeatRequest = struct {
    expected_version: u64,
    generation: u64,
};

pub const ExtendRequest = struct {
    expected_version: u64,
    generation: u64,
    duration_seconds: i64,
};

pub const ChallengeRequest = struct {
    expected_version: u64,
    purpose: []const u8,
};

pub const FreeRequest = struct {
    expected_version: u64,
    generation: u64,
    challenge_id: []const u8,
    receipt: []const u8,
};

pub const Lease = struct {
    ID: []const u8 = "",
    WaiterID: []const u8 = "",
    Holder: []const u8 = "",
    Generation: u64 = 0,
    ExpiresAt: []const u8 = "",
};

pub const Waiter = struct {
    ID: []const u8 = "",
    LeaseID: []const u8 = "",
    Holder: []const u8 = "",
};

pub const Snapshot = struct {
    BoardID: []const u8 = "",
    Phase: []const u8 = "",
    Generation: u64 = 0,
    AgentHighWater: u64 = 0,
    Version: u64 = 0,
    Lease: ?Lease = null,
    Queue: ?[]const Waiter = null,
};

pub const CommandResponse = struct {
    snapshot: Snapshot,
};

pub const Liveness = struct {
    held: bool = false,
    lease_id: []const u8 = "",
    overdue: bool = false,
    explain: []const u8 = "",
};

pub const HeartbeatResponse = struct {
    snapshot: Snapshot,
    liveness: Liveness = .{},
};

pub const NeutralChallenge = struct {
    id: []const u8 = "",
    nonce: []const u8 = "",
    board_id: []const u8 = "",
    purpose: []const u8 = "",
    lease_id: []const u8 = "",
    generation: u64 = 0,
    snapshot_version: u64 = 0,
    agent_high_water: u64 = 0,
    fixture_revision: []const u8 = "",
    profile_sha256: []const u8 = "",
    restore_policy: []const u8 = "",
    issued_at: []const u8 = "",
    expires_at: []const u8 = "",
};

pub const Problem = struct {
    code: []const u8 = "",
    detail: []const u8 = "",
    retryable: bool = false,
    correlation_id: []const u8 = "",
};

pub fn validBoardId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_board_id_len) return false;
    if (std.mem.eql(u8, id, ".") or std.mem.indexOf(u8, id, "..") != null) return false;
    for (id) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
        if (!ok) return false;
    }
    return true;
}

pub fn generateUuidV7(io: std.Io) [36]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const ms_signed = std.Io.Clock.real.now(io).toMilliseconds();
    var ms: u64 = if (ms_signed > 0) @intCast(ms_signed) else 0;
    var i: usize = 6;
    while (i > 0) {
        i -= 1;
        bytes[i] = @truncate(ms);
        ms >>= 8;
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x70;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;

    const hex = std.fmt.bytesToHex(bytes, .lower);
    var out: [36]u8 = undefined;
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
    return out;
}

pub fn validUuidV7(id: []const u8) bool {
    if (id.len != 36) return false;
    if (id[8] != '-' or id[13] != '-' or id[18] != '-' or id[23] != '-') return false;
    if (id[14] != '7') return false;
    if (id[19] != '8' and id[19] != '9' and id[19] != 'a' and id[19] != 'b') return false;
    for (id, 0..) |c, idx| {
        if (idx == 8 or idx == 13 or idx == 18 or idx == 23) continue;
        const hex = (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
        if (!hex) return false;
    }
    return true;
}

pub fn isUnavailablePhase(phase: []const u8) bool {
    return std.mem.eql(u8, phase, "quarantined") or
        std.mem.eql(u8, phase, "recovering") or
        std.mem.eql(u8, phase, "recovery_required");
}

pub fn isReleasablePhase(phase: []const u8) bool {
    return std.mem.eql(u8, phase, "active") or
        std.mem.eql(u8, phase, "yield_requested") or
        std.mem.eql(u8, phase, "draining");
}

pub fn isLiveLease(snapshot: Snapshot, lease_id: []const u8, request_id: []const u8) bool {
    const lease = snapshot.Lease orelse return false;
    return std.mem.eql(u8, lease.ID, lease_id) and std.mem.eql(u8, lease.WaiterID, request_id);
}

pub fn isWaiterQueued(snapshot: Snapshot, request_id: []const u8, lease_id: []const u8) bool {
    const queue = snapshot.Queue orelse return false;
    for (queue) |waiter| {
        if (std.mem.eql(u8, waiter.ID, request_id) and std.mem.eql(u8, waiter.LeaseID, lease_id)) {
            return true;
        }
    }
    return false;
}

pub fn parseJson(comptime T: type, allocator: std.mem.Allocator, body: []const u8) !std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, body, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch return error.CustodianUnavailable;
}

pub fn parseProblem(allocator: std.mem.Allocator, body: []const u8) ?std.json.Parsed(Problem) {
    return std.json.parseFromSlice(Problem, allocator, body, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch null;
}

pub fn encodeJsonAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, value, .{});
}

pub fn encodeBase64Alloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const enc = std.base64.standard.Encoder;
    const out = try allocator.alloc(u8, enc.calcSize(raw.len));
    _ = enc.encode(out, raw);
    return out;
}

test "custodian UUIDv7 generator matches durable server identifier validation" {
    const a = generateUuidV7(std.testing.io);
    const b = generateUuidV7(std.testing.io);
    try std.testing.expect(validUuidV7(&a));
    try std.testing.expect(validUuidV7(&b));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    try std.testing.expect(!validUuidV7("not-a-uuid"));
    try std.testing.expect(!validUuidV7("0193a8b2-0000-4000-8000-000000000001"));
    try std.testing.expect(validBoardId("ek-ra8d2"));
    try std.testing.expect(!validBoardId("../ek-ra8d2"));
    try std.testing.expect(!validBoardId("."));
    try std.testing.expect(!validBoardId(".."));
    try std.testing.expect(!validBoardId("a..b"));
    try std.testing.expect(validBoardId("ek-ra8d2.1"));
}
