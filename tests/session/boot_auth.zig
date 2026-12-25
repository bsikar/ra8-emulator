//! RA8EMU-1271: execute current signed firmware in ReleaseFast; README pins provenance.
const std = @import("std");
const builtin = @import("builtin");
const ra8 = @import("ra8");
const fixture = @import("boot_auth_fixture.zig");

fn rejected(case: fixture.Case, expected: u16) !void {
    const outcome = try fixture.boot(case);
    try std.testing.expect(outcome.crc_a and outcome.crc_b);
    try std.testing.expectEqual(@as(?u16, expected), outcome.gate_result);
    const selected: ra8.session.boot_slots.Which = if (case.seq_a >= case.seq_b) .a else .b;
    try std.testing.expectEqual(@as(?ra8.session.boot_slots.Which, selected), outcome.gate_slot);
    try std.testing.expectEqual(@as(u32, 0), outcome.marker);
    try std.testing.expect(outcome.dfu);
}

test "current firmware authentic A and B controls execute distinct payload markers" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const a = try fixture.boot(.{ .seq_a = 3 });
    try std.testing.expect(a.crc_a and a.crc_b);
    try std.testing.expectEqual(@as(?ra8.session.boot_slots.Which, .a), a.gate_slot);
    try std.testing.expectEqual(@as(?u16, 0), a.gate_result);
    try std.testing.expectEqual(fixture.marker_a, a.marker);
    try std.testing.expect(!a.dfu);
    const b = try fixture.boot(.{});
    try std.testing.expect(b.crc_a and b.crc_b);
    try std.testing.expectEqual(@as(?ra8.session.boot_slots.Which, .b), b.gate_slot);
    try std.testing.expectEqual(@as(?u16, 0), b.gate_result);
    try std.testing.expectEqual(fixture.marker_b, b.marker);
    try std.testing.expect(!b.dfu);
}

test "body tampering with recomputed outer CRC is rejected by the firmware digest gate" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    try rejected(.{ .fault_b = .body }, 0x502);
    try rejected(.{ .fault_a = .body, .seq_a = 3 }, 0x502);
}

test "invalid ECDSA and wrong root signatures never launch despite valid body CRC" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    // backend_psa.verifyHash maps PSA_ERROR_INVALID_SIGNATURE to 0x405.
    for ([_]fixture.Fault{ .signature, .wrong_root }) |fault| {
        try rejected(.{ .fault_b = fault }, 0x405);
        try rejected(.{ .fault_a = fault, .seq_a = 3 }, 0x405);
    }
}

test "forged signed version metadata is rejected rather than authenticated by outer CRC" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const outcome = try fixture.boot(.{ .fault_b = .version });
    try std.testing.expect(outcome.crc_a and outcome.crc_b);
    try std.testing.expectEqual(@as(?u16, 0x405), outcome.gate_result);
    try std.testing.expectEqual(@as(?u16, null), outcome.antirollback_result);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), outcome.counter_word);
    try std.testing.expectEqual(@as(u32, 0), outcome.marker);
    try std.testing.expect(outcome.dfu);
}

test "malformed ROT1 magic body length and signature length fail firmware screening" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    try rejected(.{ .fault_b = .magic }, 0x501);
    try rejected(.{ .fault_b = .format_version }, 0x501);
    try rejected(.{ .fault_b = .body_length }, 0x105);
    try rejected(.{ .fault_b = .sig_length }, 0x105);
}

test "a truncated ROT1 signature tail is rejected by the firmware verifier" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    try rejected(.{ .fault_b = .truncated }, 0x405);
}

test "newer CRC valid unauthentic B enters DFU instead of falling back to authentic A" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const outcome = try fixture.boot(.{ .fault_b = .signature });
    try std.testing.expect(outcome.crc_a and outcome.crc_b);
    try std.testing.expectEqual(@as(?ra8.session.boot_slots.Which, .b), outcome.gate_slot);
    try std.testing.expect(outcome.gate_result != null and outcome.gate_result.? != 0);
    try std.testing.expectEqual(@as(u32, 0), outcome.marker);
    try std.testing.expect(outcome.dfu);
}

test "neither authentic slot and explicit DFU request have deterministic recovery" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const neither = try fixture.boot(.{ .fault_a = .signature, .fault_b = .signature });
    try std.testing.expect(neither.crc_a and neither.crc_b);
    try std.testing.expectEqual(@as(?u16, 0x405), neither.gate_result);
    try std.testing.expectEqual(@as(u32, 0), neither.marker);
    try std.testing.expect(neither.dfu);
    const requested = try fixture.boot(.{ .trigger = true });
    try std.testing.expect(requested.crc_a and requested.crc_b);
    try std.testing.expectEqual(@as(?u16, null), requested.gate_result);
    try std.testing.expectEqual(@as(u32, 0), requested.marker);
    try std.testing.expect(requested.dfu);
}

test "authentic v2 persists across reset and fresh restart and rejects v1 downgrade" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    {
        var rig = try fixture.openRig(dir, "rot-ar.nv");
        defer rig.deinit();

        // Virgin device accepts authentic v2 and durably commits floor = 2.
        const first = try fixture.bootOn(&rig, .{ .seq_a = 1, .seq_b = 2 });
        try std.testing.expectEqual(@as(?u16, 0), first.gate_result);
        try std.testing.expectEqual(@as(?u16, 0), first.antirollback_result);
        try std.testing.expectEqual(@as(u32, 2), first.counter_word);
        try std.testing.expectEqual(fixture.marker_b, first.marker);
        try std.testing.expect(!first.dfu);

        // After MCU reset, authentic v1 (downgrade) passes ECDSA but is denied by anti-rollback.
        try fixture.resetRig(&rig);
        const downgrade = try fixture.bootOn(&rig, .{ .seq_a = 3, .seq_b = 2 });
        try std.testing.expectEqual(@as(?ra8.session.boot_slots.Which, .a), downgrade.gate_slot);
        try std.testing.expectEqual(@as(?u16, 0), downgrade.gate_result);
        try std.testing.expectEqual(@as(?u16, 0x501), downgrade.antirollback_result);
        try std.testing.expectEqual(@as(u32, 2), downgrade.counter_word);
        try std.testing.expectEqual(@as(u32, 0), downgrade.marker);
        try std.testing.expect(downgrade.dfu);

        // After MCU reset, equal-version v2 still boots per documented firmware policy.
        try fixture.resetRig(&rig);
        const equal_after_reset = try fixture.bootOn(&rig, .{ .seq_a = 1, .seq_b = 4 });
        try std.testing.expectEqual(@as(?u16, 0), equal_after_reset.gate_result);
        try std.testing.expectEqual(@as(?u16, 0), equal_after_reset.antirollback_result);
        try std.testing.expectEqual(fixture.marker_b, equal_after_reset.marker);
        try std.testing.expect(!equal_after_reset.dfu);
    }

    // Fresh emulator instance reopening persisted nonvolatile MRAM rejects v1 downgrade
    // and still accepts equal-version v2.
    {
        var fresh = try fixture.openRig(dir, "rot-ar.nv");
        defer fresh.deinit();

        const downgrade_reopened = try fixture.bootOn(&fresh, .{ .seq_a = 5, .seq_b = 2 });
        try std.testing.expectEqual(@as(?u16, 0), downgrade_reopened.gate_result);
        try std.testing.expectEqual(@as(?u16, 0x501), downgrade_reopened.antirollback_result);
        try std.testing.expectEqual(@as(u32, 2), downgrade_reopened.counter_word);
        try std.testing.expectEqual(@as(u32, 0), downgrade_reopened.marker);
        try std.testing.expect(downgrade_reopened.dfu);

        try fixture.resetRig(&fresh);
        const equal_reopened = try fixture.bootOn(&fresh, .{ .seq_a = 1, .seq_b = 6 });
        try std.testing.expectEqual(@as(?u16, 0), equal_reopened.gate_result);
        try std.testing.expectEqual(@as(?u16, 0), equal_reopened.antirollback_result);
        try std.testing.expectEqual(fixture.marker_b, equal_reopened.marker);
        try std.testing.expect(!equal_reopened.dfu);
    }
}

test "commit failure and OTP rewrite conflict deny launch without silently advancing floor" {
    if (builtin.mode != .fast) return error.SkipZigTest;

    // Injected nonvolatile backing commit failure on virgin device default-denies launch.
    const io_fail = try fixture.boot(.{ .seq_a = 3, .fail_nv_commit = true });
    try std.testing.expectEqual(@as(?u16, 0), io_fail.gate_result);
    try std.testing.expectEqual(@as(?u16, 0x204), io_fail.antirollback_result);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), io_fail.counter_word);
    try std.testing.expectEqual(@as(u32, 0), io_fail.marker);
    try std.testing.expect(io_fail.dfu);

    // Authentic v1 programs OTP-with-ECC cell 0x02E0_7600 to 1. Subsequent attempt by
    // current firmware to overwrite that same OTP cell with 2 triggers PRGERR (0x204)
    // rather than silently launching v2 while leaving the floor at 1.
    var rig = try fixture.openRig(null, null);
    defer rig.deinit();

    const v1 = try fixture.bootOn(&rig, .{ .seq_a = 3, .seq_b = 1 });
    try std.testing.expectEqual(@as(?u16, 0), v1.gate_result);
    try std.testing.expectEqual(@as(?u16, 0), v1.antirollback_result);
    try std.testing.expectEqual(@as(u32, 1), v1.counter_word);
    try std.testing.expectEqual(fixture.marker_a, v1.marker);

    try fixture.resetRig(&rig);
    const v2_conflict = try fixture.bootOn(&rig, .{ .seq_a = 1, .seq_b = 4 });
    try std.testing.expectEqual(@as(?u16, 0), v2_conflict.gate_result);
    try std.testing.expectEqual(@as(?u16, 0x204), v2_conflict.antirollback_result);
    try std.testing.expectEqual(@as(u32, 1), v2_conflict.counter_word);
    try std.testing.expectEqual(@as(u32, 0), v2_conflict.marker);
    try std.testing.expect(v2_conflict.dfu);
}
