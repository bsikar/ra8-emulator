//! Blake3-128 post-state digest and divergence detection (Section 2.3 & 2.5).
//!
//! Complex slots (MMIO, PPB/SCS, Fabric, or components) verify state integrity
//! upon redo by re-executing the slot and checking the post-state digest against
//! the recorded digest.
//!
//! The digest is Blake3 truncated to 128 bits (16 bytes) over:
//! 1. Complete architectural core register state (`ArchState`).
//! 2. Serialized pre/post-state of touched sections (`micro_bytes`).
//!
//! A mismatch refuses visibly with the exact slot position, never continuing.
const std = @import("std");

const fields = @import("ra8_board").snapshot.run.fields;
const slot_mod = @import("window_slot.zig");

pub const Position = slot_mod.Position;
pub const Core = slot_mod.Core;
pub const ArchState = slot_mod.ArchState;

pub const Digest = [16]u8;

pub const DivergenceRefusal = struct {
    position: Position,
    expected_digest: Digest,
    actual_digest: Digest,
    core: Core = .cpu0,

    pub fn format(
        self: DivergenceRefusal,
        writer: anytype,
    ) !void {
        const exp_hex = std.fmt.bytesToHex(self.expected_digest, .lower);
        const act_hex = std.fmt.bytesToHex(self.actual_digest, .lower);
        try writer.print(
            "HistoryDivergence at round={d} phase={s} offset={d}: expected {s}, got {s}",
            .{
                self.position.r,
                @tagName(self.position.phase),
                self.position.o,
                &exp_hex,
                &act_hex,
            },
        );
    }
};

pub const RedoError = error{
    HistoryDivergence,
    RequiresReExecution,
    BarrierReached,
};

/// Computes the Blake3-128 post-state digest over core register state plus touched sections.
pub fn computeDigest(arch: *const ArchState, micro_bytes: []const u8) Digest {
    // Struct padding and inactive optional payloads are not guest state.
    var hasher = std.crypto.hash.Blake3.init(.{});
    fields.hash(&hasher, arch.*);
    hasher.update(micro_bytes);
    var full: [32]u8 = undefined;
    hasher.final(&full);
    return full[0..16].*;
}

/// Verifies that re-executing a complex slot produced the exact post-state digest.
/// On mismatch, fills `out_refusal` with the exact slot position and returns `error.HistoryDivergence`.
pub fn verifyRedoDigest(
    expected: Digest,
    arch: *const ArchState,
    micro_bytes: []const u8,
    pos: Position,
    core: Core,
    out_refusal: ?*DivergenceRefusal,
) error{HistoryDivergence}!void {
    const actual = computeDigest(arch, micro_bytes);
    if (!std.mem.eql(u8, &actual, &expected)) {
        if (out_refusal) |refusal| {
            refusal.* = .{
                .position = pos,
                .expected_digest = expected,
                .actual_digest = actual,
                .core = core,
            };
        }
        return error.HistoryDivergence;
    }
}

test "window_digest computeDigest is deterministic and sensitive to ArchState and micro_bytes" {
    var a: ArchState = .{};
    var b: ArchState = .{};
    const d1 = computeDigest(&a, "slot-bytes");
    const d2 = computeDigest(&a, "slot-bytes");
    try std.testing.expectEqualSlices(u8, &d1, &d2);

    const d_micro = computeDigest(&a, "slot-byteZ");
    try std.testing.expect(!std.mem.eql(u8, &d1, &d_micro));

    b.retired = 1;
    const d_arch = computeDigest(&b, "slot-bytes");
    try std.testing.expect(!std.mem.eql(u8, &d1, &d_arch));
}

test "window_digest verifyRedoDigest accepts match and populates formatted DivergenceRefusal on mismatch" {
    var arch: ArchState = .{ .slots = 42 };
    const expected = computeDigest(&arch, &.{ 1, 2, 3 });
    const pos: Position = .{ .branch = 0, .r = 9, .phase = .cpu1, .o = 4, .gap = .retired };

    var refusal: DivergenceRefusal = undefined;
    try verifyRedoDigest(expected, &arch, &.{ 1, 2, 3 }, pos, .cpu1, &refusal);

    arch.slots = 43;
    try std.testing.expectError(
        error.HistoryDivergence,
        verifyRedoDigest(expected, &arch, &.{ 1, 2, 3 }, pos, .cpu1, &refusal),
    );
    try std.testing.expectEqual(pos, refusal.position);
    try std.testing.expectEqual(Core.cpu1, refusal.core);
    try std.testing.expectEqualSlices(u8, &expected, &refusal.expected_digest);

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try refusal.format(&w);
    const msg = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, msg, "round=9 phase=cpu1 offset=4") != null);
}
