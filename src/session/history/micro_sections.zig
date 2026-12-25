//! Compact board-section extraction for reverse-window micro-checkpoints.
//! Extracts only touched or changed board sections from pre-step side snapshots
//! into valid snapshot-file streams restorable by `micro_checkpoint.restoreBytes`.
const std = @import("std");

const board_snap = @import("ra8_board").snapshot.run;

const file = board_snap.file;

const header_bytes: usize = file.magic.len + @sizeOf(u32);
const section_header_bytes: usize = @sizeOf(u32) + @sizeOf(u64);

pub const CompactCapture = struct {
    bytes: []u8 = &.{},
    touched_mask: u64 = 0,

    pub fn deinit(self: *CompactCapture, allocator: std.mem.Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Whether `kind` is a board/peripheral section handled by `micro_checkpoint`.
fn isBoardSection(kind: file.Kind) bool {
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
fn bitOf(kind: file.Kind) u64 {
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

const PostIndex = struct {
    payloads: [64]?[]const u8 = @splat(null),
    valid: bool = false,
};

/// Indexes board sections in `post_side` in a single O(S) linear pass so
/// `diffMask` avoids O(S^2) repeated full-buffer scans via `Reader.find`.
/// Malformed or duplicate board sections invalidate the index (matching
/// `file.Reader.find(...) catch null` semantics).
fn indexPostSections(post_side: []const u8) PostIndex {
    var out: PostIndex = .{};
    var reader = file.Reader.open(post_side) catch return out;
    var seen: u64 = 0;
    var dupes: u64 = 0;
    while (reader.next() catch return .{}) |sec| {
        if (!isBoardSection(sec.kind)) continue;
        const k: u32 = @backingInt(sec.kind);
        if (k >= 64) continue;
        const bit = @as(u64, 1) << @intCast(k);
        if ((seen & bit) != 0) {
            dupes |= bit;
            out.payloads[k] = null;
            continue;
        }
        seen |= bit;
        out.payloads[k] = sec.payload;
    }
    if (dupes != 0) {
        var rem = dupes;
        while (rem != 0) : (rem &= rem - 1) {
            out.payloads[@ctz(rem)] = null;
        }
    }
    out.valid = true;
    return out;
}

/// Computes the bitmask of board sections whose payloads differ between `pre` and `post`.
pub fn diffMask(pre_side: []const u8, post_side: []const u8) !u64 {
    if (pre_side.len == 0) return 0;
    if (pre_side.len == post_side.len and std.mem.eql(u8, pre_side, post_side)) return 0;

    var reader = file.Reader.open(pre_side) catch return 0;
    const post_idx = indexPostSections(post_side);
    var mask: u64 = 0;
    while (try reader.next()) |sec| {
        if (!isBoardSection(sec.kind)) continue;
        const k: u32 = @backingInt(sec.kind);
        if (k >= 64) continue;
        const post_payload = if (post_idx.valid) post_idx.payloads[k] else null;
        if (post_payload == null or !std.mem.eql(u8, sec.payload, post_payload.?)) {
            mask |= @as(u64, 1) << @intCast(k);
        }
    }
    return mask;
}

/// Copies only the board sections selected by `mask` from `pre_side` into a
/// standalone compact `file`-formatted micro-checkpoint buffer using a single
/// exact-size allocation (zero reallocs, zero intermediate `Allocating` copy).
pub fn extractMask(allocator: std.mem.Allocator, pre_side: []const u8, mask: u64) !CompactCapture {
    if (mask == 0 or pre_side.len == 0) return .{};
    var reader = file.Reader.open(pre_side) catch return .{};

    var picked: [64]file.Section = undefined;
    var picked_len: usize = 0;
    var total_bytes: usize = header_bytes;
    var written_mask: u64 = 0;

    while (try reader.next()) |sec| {
        if (!isBoardSection(sec.kind)) continue;
        const bit = bitOf(sec.kind);
        if ((mask & bit) == 0) continue;
        if (picked_len < picked.len) {
            picked[picked_len] = sec;
            picked_len += 1;
            total_bytes += section_header_bytes + sec.payload.len;
            written_mask |= bit;
        } else {
            return extractMaskFallback(allocator, pre_side, mask);
        }
    }
    if (picked_len == 0) return .{};

    const buf = try allocator.alloc(u8, total_bytes);
    errdefer allocator.free(buf);
    var writer = std.Io.Writer.fixed(buf);
    try file.writeHeader(&writer);
    for (picked[0..picked_len]) |sec| {
        try file.writeSectionHeader(&writer, sec.kind, sec.payload.len);
        try writer.writeAll(sec.payload);
    }
    std.debug.assert(writer.end == total_bytes);
    return .{
        .bytes = buf,
        .touched_mask = written_mask,
    };
}

/// Spill path if a snapshot ever contains more than 64 matching board sections.
fn extractMaskFallback(allocator: std.mem.Allocator, pre_side: []const u8, mask: u64) !CompactCapture {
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

test "diffMask identical and single-pass changed sections match semantics" {
    var pre_stream: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer pre_stream.deinit();
    try file.writeHeader(&pre_stream.writer);
    try file.writeSectionHeader(&pre_stream.writer, .cpu, 4);
    try pre_stream.writer.writeAll("CPU0");
    try file.writeSectionHeader(&pre_stream.writer, .timers, 4);
    try pre_stream.writer.writeAll("TIM0");
    try file.writeSectionHeader(&pre_stream.writer, .display, 4);
    try pre_stream.writer.writeAll("DSP0");

    var post_stream: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer post_stream.deinit();
    try file.writeHeader(&post_stream.writer);
    try file.writeSectionHeader(&post_stream.writer, .cpu, 4);
    try post_stream.writer.writeAll("CPU1");
    try file.writeSectionHeader(&post_stream.writer, .timers, 4);
    try post_stream.writer.writeAll("TIM1");
    try file.writeSectionHeader(&post_stream.writer, .display, 4);
    try post_stream.writer.writeAll("DSP0");

    try std.testing.expectEqual(@as(u64, 0), try diffMask(pre_stream.written(), pre_stream.written()));
    const mask = try diffMask(pre_stream.written(), post_stream.written());
    try std.testing.expectEqual(bitOf(.timers), mask);

    var cap = try captureCompact(std.testing.allocator, pre_stream.written(), post_stream.written(), 0);
    defer cap.deinit(std.testing.allocator);
    try std.testing.expectEqual(bitOf(.timers), cap.touched_mask);

    var reader = try file.Reader.open(cap.bytes);
    const sec = (try reader.next()).?;
    try std.testing.expectEqual(file.Kind.timers, sec.kind);
    try std.testing.expectEqualStrings("TIM0", sec.payload);
    try std.testing.expect((try reader.next()) == null);
}
