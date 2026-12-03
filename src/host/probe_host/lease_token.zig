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
    const generation = std.fmt.parseInt(u64, gen_str, 10) catch return error.MalformedLeaseToken;
    const expires_unix = std.fmt.parseInt(u64, exp_str, 10) catch return error.MalformedLeaseToken;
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

pub fn verifyNow(
    raw: []const u8,
    key: Key,
    expected_board_id: []const u8,
    expected_serial: []const u8,
    io: std.Io,
    fence: *target_lease.Fence,
) Error!Token {
    return verify(raw, key, expected_board_id, expected_serial, nowUnix(io), fence);
}

fn checkField(value: []const u8) Error!void {
    if (value.len == 0) return error.MalformedLeaseToken;
    for (value) |byte| {
        if (byte <= ' ' or byte >= 0x7f or byte == ':') return error.MalformedLeaseToken;
    }
}
