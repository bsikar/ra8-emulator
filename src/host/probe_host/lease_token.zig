//! HMAC-SHA256 signed, expiring external lease tokens for probe-agent fencing.
//! Format: `<board_id>:<serial>:<generation>:<expires_unix>:<hex_mac>`.
const std = @import("std");

const auth = @import("auth.zig");
const target_lease = @import("../target_lease.zig");

const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

pub const Key = auth.Key;

pub const Error = error{
    MalformedLeaseToken,
    BadLeaseSignature,
    LeaseExpired,
    LeaseTargetMismatch,
    StaleLeaseGeneration,
};

pub const Token = struct {
    board_id: []const u8,
    serial: []const u8,
    generation: u64,
    expires_unix: u64,
};

pub const Verified = struct {
    token: Token,
    mac: [32]u8,
};

pub fn nowUnix(io: std.Io) u64 {
    const secs = std.Io.Clock.real.now(io).toSeconds();
    return if (secs > 0) @intCast(secs) else 0;
}

/// Formats and signs `token` as `<board_id>:<serial>:<generation>:<expires_unix>:<hex_mac>`.
pub fn format(key: Key, token: Token, out: []u8) ![]const u8 {
    try checkField(token.board_id);
    try checkField(token.serial);
    if (token.generation == 0) return error.MalformedLeaseToken;
    const payload = std.fmt.bufPrint(out, "{s}:{s}:{d}:{d}", .{
        token.board_id,
        token.serial,
        token.generation,
        token.expires_unix,
    }) catch return error.BufferTooSmall;
    var mac: [32]u8 = undefined;
    Hmac.create(&mac, payload, &key);
    const suffix = std.fmt.bufPrint(out[payload.len..], ":{x}", .{&mac}) catch return error.BufferTooSmall;
    return out[0 .. payload.len + suffix.len];
}

pub fn parse(raw: []const u8) Error!Verified {
    var parts = std.mem.splitScalar(u8, raw, ':');
    const board_id = parts.next() orelse return error.MalformedLeaseToken;
    const serial = parts.next() orelse return error.MalformedLeaseToken;
    const gen_str = parts.next() orelse return error.MalformedLeaseToken;
    const exp_str = parts.next() orelse return error.MalformedLeaseToken;
    const mac_hex = parts.next() orelse return error.MalformedLeaseToken;
    if (parts.next() != null) return error.MalformedLeaseToken;
    try checkField(board_id);
    try checkField(serial);
    const generation = parseDecimal(gen_str) catch return error.MalformedLeaseToken;
    const expires_unix = parseDecimal(exp_str) catch return error.MalformedLeaseToken;
    if (generation == 0) return error.MalformedLeaseToken;
    if (mac_hex.len != 64) return error.MalformedLeaseToken;
    var mac: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&mac, mac_hex) catch return error.MalformedLeaseToken;
    return .{
        .token = .{
            .board_id = board_id,
            .serial = serial,
            .generation = generation,
            .expires_unix = expires_unix,
        },
        .mac = mac,
    };
}

pub fn verify(
    raw: []const u8,
    key: Key,
    expected_board_id: []const u8,
    expected_serial: []const u8,
    now_unix: u64,
    fence: *target_lease.Fence,
) Error!Token {
    const parsed = try parse(raw);
    const payload = raw[0 .. raw.len - 65];
    var expected_mac: [32]u8 = undefined;
    Hmac.create(&expected_mac, payload, &key);
    if (!std.crypto.timing_safe.eql([32]u8, parsed.mac, expected_mac)) return error.BadLeaseSignature;
    if (parsed.token.expires_unix <= now_unix) return error.LeaseExpired;
    if (expected_board_id.len == 0 or expected_serial.len == 0) return error.LeaseTargetMismatch;
    if (!std.mem.eql(u8, parsed.token.board_id, expected_board_id) or
        !std.mem.eql(u8, parsed.token.serial, expected_serial)) return error.LeaseTargetMismatch;
    fence.admit(parsed.token.generation) catch return error.StaleLeaseGeneration;
    return parsed.token;
}

fn parseDecimal(text: []const u8) !u64 {
    if (text.len == 0) return error.MalformedLeaseToken;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return error.MalformedLeaseToken;
    }
    return std.fmt.parseInt(u64, text, 10);
}

fn checkField(value: []const u8) Error!void {
    if (value.len == 0) return error.MalformedLeaseToken;
    for (value) |byte| {
        if (byte <= ' ' or byte >= 0x7f or byte == ':') return error.MalformedLeaseToken;
    }
}

const lease_token = @This();

const test_key: lease_token.Key = @splat(0x5a);

test "lease_token signs verifies and enforces expiration target and monotonic fence" {
    var buf: [256]u8 = undefined;
    const tok_str = try lease_token.format(test_key, .{
        .board_id = "ek-ra8d2",
        .serial = "001086567198",
        .generation = 2,
        .expires_unix = 2000,
    }, &buf);

    var fence: target_lease.Fence = .{};
    const verified = try lease_token.verify(tok_str, test_key, "ek-ra8d2", "001086567198", 1500, &fence);
    try std.testing.expectEqualStrings("ek-ra8d2", verified.board_id);
    try std.testing.expectEqualStrings("001086567198", verified.serial);
    try std.testing.expectEqual(@as(u64, 2), verified.generation);
    try std.testing.expectEqual(@as(u64, 2), fence.newest);

    // Same generation (>= fence.newest) is permitted; older generation is rejected.
    _ = try lease_token.verify(tok_str, test_key, "ek-ra8d2", "001086567198", 1999, &fence);

    var gen1_buf: [256]u8 = undefined;
    const gen1 = try lease_token.format(test_key, .{
        .board_id = "ek-ra8d2",
        .serial = "001086567198",
        .generation = 1,
        .expires_unix = 2000,
    }, &gen1_buf);
    try std.testing.expectError(
        error.StaleLeaseGeneration,
        lease_token.verify(gen1, test_key, "ek-ra8d2", "001086567198", 1500, &fence),
    );

    // Expired timestamp (expires_unix <= now).
    try std.testing.expectError(
        error.LeaseExpired,
        lease_token.verify(tok_str, test_key, "ek-ra8d2", "001086567198", 2000, &fence),
    );

    // Wrong board or serial.
    try std.testing.expectError(
        error.LeaseTargetMismatch,
        lease_token.verify(tok_str, test_key, "fpb-ra8e1", "001086567198", 1500, &fence),
    );
    try std.testing.expectError(
        error.LeaseTargetMismatch,
        lease_token.verify(tok_str, test_key, "ek-ra8d2", "009999999999", 1500, &fence),
    );
}

test "lease_token rejects tampered signature and malformed tokens" {
    var buf: [256]u8 = undefined;
    const tok_str = try lease_token.format(test_key, .{
        .board_id = "fpb-ra8e1",
        .serial = "001083322193",
        .generation = 5,
        .expires_unix = 5000,
    }, &buf);

    var tampered: [256]u8 = undefined;
    @memcpy(tampered[0..tok_str.len], tok_str);
    tampered[tok_str.len - 1] = if (tampered[tok_str.len - 1] == '0') '1' else '0';

    var fence: target_lease.Fence = .{};
    try std.testing.expectError(
        error.BadLeaseSignature,
        lease_token.verify(tampered[0..tok_str.len], test_key, "fpb-ra8e1", "001083322193", 1000, &fence),
    );

    const wrong_key: lease_token.Key = @splat(0xa5);
    try std.testing.expectError(
        error.BadLeaseSignature,
        lease_token.verify(tok_str, wrong_key, "fpb-ra8e1", "001083322193", 1000, &fence),
    );

    try std.testing.expectError(
        error.MalformedLeaseToken,
        lease_token.verify("ek-ra8d2:123:1:5000", test_key, "ek-ra8d2", "123", 1000, &fence),
    );
    try std.testing.expectError(
        error.MalformedLeaseToken,
        lease_token.verify(
            "ek-ra8d2:123:notnum:5000:" ++ "0000000000000000000000000000000000000000000000000000000000000000",
            test_key,
            "ek-ra8d2",
            "123",
            1000,
            &fence,
        ),
    );
    try std.testing.expectError(
        error.MalformedLeaseToken,
        lease_token.verify("ek-ra8d2:123:1:5000:abcd", test_key, "ek-ra8d2", "123", 1000, &fence),
    );
    const z64 = "0000000000000000000000000000000000000000000000000000000000000000";
    try std.testing.expectError(error.MalformedLeaseToken, lease_token.parse("ek-ra8d2:123:0:5000:" ++ z64));
    try std.testing.expectError(error.MalformedLeaseToken, lease_token.parse("ek-ra8d2:123:+1:5000:" ++ z64));
    try std.testing.expectError(error.MalformedLeaseToken, lease_token.parse("ek-ra8d2:123:1_0:5000:" ++ z64));
    try std.testing.expectEqual(@as(u64, 0), fence.newest);
}
