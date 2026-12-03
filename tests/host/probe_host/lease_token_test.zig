const std = @import("std");

const ra8 = @import("ra8");

const lease_token = ra8.host.probe_host.lease_token;
const target_lease = ra8.host.target_lease;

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
        lease_token.verify("ek-ra8d2:123:notnum:5000:" ++ "0000000000000000000000000000000000000000000000000000000000000000", test_key, "ek-ra8d2", "123", 1000, &fence),
    );
    try std.testing.expectError(
        error.MalformedLeaseToken,
        lease_token.verify("ek-ra8d2:123:1:5000:abcd", test_key, "ek-ra8d2", "123", 1000, &fence),
    );
    try std.testing.expectEqual(@as(u64, 0), fence.newest);
}
