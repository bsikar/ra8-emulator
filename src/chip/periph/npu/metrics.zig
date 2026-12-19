//! Ethos-U55 active and stall cycle counters and helpers.
const std = @import("std");

/// Snapshot of Ethos-U55 NPU execution and stall cycle counters.
pub const Metrics = struct {
    npu_active_cycles: u64 = 0,
    npu_stall_cycles: u64 = 0,
};

/// 128-bit AXI beat width in bytes for Ethos-U55.
pub const axi_beat_bytes: u64 = 16;

/// Compute stand-in command active cycles from bytes moved.
pub fn standInActive(bytes: u32) u64 {
    if (bytes == 0) return 0;
    return @max(@as(u64, 1), (@as(u64, bytes) + axi_beat_bytes - 1) / axi_beat_bytes);
}

/// Compute stand-in command stall cycles (AXI serialization / bus fault wait).
pub fn standInStall(bytes: u32, in_place: bool, faulted: bool) u64 {
    const beats = standInActive(bytes);
    if (faulted) return @max(@as(u64, 1), beats);
    if (beats == 0) return 0;
    return if (in_place) beats else (beats + 1) / 2;
}

// --- tests ---

test "standInActive and standInStall derive cycles deterministically from byte count" {
    try std.testing.expectEqual(@as(u64, 0), standInActive(0));
    try std.testing.expectEqual(@as(u64, 1), standInActive(1));
    try std.testing.expectEqual(@as(u64, 4), standInActive(64));
    try std.testing.expectEqual(@as(u64, 2), standInStall(64, false, false));
    try std.testing.expectEqual(@as(u64, 4), standInStall(64, true, false));
    try std.testing.expectEqual(@as(u64, 1), standInStall(0, false, true));
}
