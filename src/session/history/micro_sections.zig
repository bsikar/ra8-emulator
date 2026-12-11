//! Compact board-section extraction for reverse-window micro-checkpoints.
//! Extracts only touched or changed board sections from pre-step side snapshots
//! into valid snapshot-file streams restorable by `micro_checkpoint.restoreBytes`.
const std = @import("std");

const board_snap = @import("ra8_board").snapshot.run;

const file = board_snap.file;

pub const CompactCapture = struct {
    bytes: []u8 = &.{},
    touched_mask: u64 = 0,

    pub fn deinit(self: *CompactCapture, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Whether `kind` is a board/peripheral section handled by `micro_checkpoint`.
pub fn isBoardSection(kind: file.Kind) bool {
    return switch (kind) {
        .registry,
        .timers,
        .serial,
        .sd,
        .wire,
        .raster,
        .display,
        .panel,
        .clocks,
        .security,
        .controllers,
        .storage,
        .signals,
        .datapath,
        .media,
        .wired,
        .channels,
        .usb,
        .rswitch,
        .npu,
        .c6,
        => true,
        else => false,
    };
}

/// Bitmask bit for `kind` when it fits in a 64-bit mask.
pub fn bitOf(kind: file.Kind) u64 {
    const k: u32 = @backingInt(kind);
    if (k >= 64) return 0;
    return @as(u64, 1) << @intCast(k);
}

/// Extracts compact pre-state board sections for a complex reverse-window slot.
/// Uses `touched_mask` when available, and adds any board section whose payload
/// changed between `pre_side` and `post_side` so timer/tick mutations without
/// bus touches are still captured.
pub fn captureCompact(
    allocator: std.mem.Allocator,
    pre_side: []const u8,
    post_side: []const u8,
    touched_mask: u64,
) !CompactCapture {
    var mask = touched_mask;
    if (post_side.len > 0) {
        mask |= try diffMask(pre_side, post_side);
    }
    return extractMask(allocator, pre_side, mask);
}

/// Computes the bitmask of board sections whose payloads differ between `pre` and `post`.
pub fn diffMask(pre_side: []const u8, post_side: []const u8) !u64 {
    if (pre_side.len == 0) return 0;
    var reader = file.Reader.open(pre_side) catch return 0;
    var mask: u64 = 0;
    while (try reader.next()) |sec| {
        if (!isBoardSection(sec.kind)) continue;
        const post_sec = (file.Reader.find(post_side, sec.kind) catch null) orelse {
            mask |= bitOf(sec.kind);
            continue;
        };
        if (!std.mem.eql(u8, sec.payload, post_sec.payload)) {
            mask |= bitOf(sec.kind);
        }
    }
    return mask;
}

/// Copies only the board sections selected by `mask` from `pre_side` into a
/// standalone compact `file`-formatted micro-checkpoint buffer.
pub fn extractMask(allocator: std.mem.Allocator, pre_side: []const u8, mask: u64) !CompactCapture {
    if (mask == 0 or pre_side.len == 0) return .{};
    var reader = file.Reader.open(pre_side) catch return .{};
    var stream: std.Io.Writer.Allocating = .init(allocator);
    defer stream.deinit();
    var written_mask: u64 = 0;
    var started = false;
    while (try reader.next()) |sec| {
        if (!isBoardSection(sec.kind)) continue;
        const bit = bitOf(sec.kind);
        if ((mask & bit) == 0) continue;
        if (!started) {
            try file.writeHeader(&stream.writer);
            started = true;
        }
        try file.writeSectionHeader(&stream.writer, sec.kind, sec.payload.len);
        try stream.writer.writeAll(sec.payload);
        written_mask |= bit;
    }
    if (written_mask == 0) return .{};
    return .{
        .bytes = try allocator.dupe(u8, stream.written()),
        .touched_mask = written_mask,
    };
}
