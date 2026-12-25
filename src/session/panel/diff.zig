//! What changed between two pictures of one panel (RA8EMU-1126): the
//! smallest box that holds every pixel whose colour differs. The pictures
//! are ARGB words as the GLCDC's output stage captures them; the alpha byte
//! is not part of what a panel shows and is not compared.
const std = @import("std");

pub const Rect = @import("../event/stream.zig").Event.Rect;

const colour: u32 = 0x00FF_FFFF;
const vec_len: usize = 8;
const Vec = @Vector(vec_len, u32);
const colour_vec: Vec = @splat(colour);

/// The whole of a `width` by `height` panel.
pub fn whole(width: u32, height: u32) Rect {
    return .{ .x = 0, .y = 0, .width = narrow(width), .height = narrow(height) };
}

/// The box of what differs between `before` and `after`, two pictures
/// `width` pixels wide and of one length, or null when they show the same.
pub fn box(before: []const u32, after: []const u32, width: u32) ?Rect {
    if (width == 0 or before.len != after.len) return null;
    const w: usize = width;
    const rows = before.len / w;
    var top: usize = 0;
    var top_first: usize = 0;
    while (top < rows) : (top += 1) {
        const from = top * w;
        if (firstDiffSpan(before[from..][0..w], after[from..][0..w], 0, w)) |col| {
            top_first = col;
            break;
        }
    }
    if (top == rows) return null;
    var bottom = rows - 1;
    var bot_first = top_first;
    while (bottom > top) : (bottom -= 1) {
        const from = bottom * w;
        if (firstDiffSpan(before[from..][0..w], after[from..][0..w], 0, w)) |col| {
            bot_first = col;
            break;
        }
    }
    var left = @min(top_first, bot_first);
    var right = lastDiffSpan(before[top * w ..][0..w], after[top * w ..][0..w], top_first, w).?;
    if (bottom > top) {
        const bot_last = lastDiffSpan(before[bottom * w ..][0..w], after[bottom * w ..][0..w], bot_first, w).?;
        right = @max(right, bot_last);
    }
    widenMiddle(before, after, w, top + 1, bottom, &left, &right);
    return .{
        .x = narrow(left),
        .y = narrow(top),
        .width = narrow(right - left + 1),
        .height = narrow(bottom - top + 1),
    };
}

fn widenMiddle(
    before: []const u32,
    after: []const u32,
    w: usize,
    start_row: usize,
    end_row: usize,
    left: *usize,
    right: *usize,
) void {
    var row = start_row;
    while (row < end_row) : (row += 1) {
        if (left.* == 0 and right.* + 1 == w) return;
        const a_row = before[row * w ..][0..w];
        const b_row = after[row * w ..][0..w];
        if (left.* > 0) {
            if (firstDiffSpan(a_row, b_row, 0, left.*)) |col| left.* = col;
        }
        if (right.* + 1 < w) {
            if (lastDiffSpan(a_row, b_row, right.* + 1, w)) |col| right.* = col;
        }
    }
}

inline fn differs(a: u32, b: u32) bool {
    return (a ^ b) & colour != 0;
}

fn firstDiffSpan(before: []const u32, after: []const u32, start: usize, end: usize) ?usize {
    var col = start;
    while (col + vec_len <= end) : (col += vec_len) {
        const va: Vec = before[col..][0..vec_len].*;
        const vb: Vec = after[col..][0..vec_len].*;
        if (@reduce(.Or, (va ^ vb) & colour_vec) != 0) {
            return firstDiffScalar(before, after, col, col + vec_len);
        }
    }
    return firstDiffScalar(before, after, col, end);
}

fn firstDiffScalar(before: []const u32, after: []const u32, start: usize, end: usize) ?usize {
    var col = start;
    while (col < end) : (col += 1) {
        if (differs(before[col], after[col])) return col;
    }
    return null;
}

fn lastDiffSpan(before: []const u32, after: []const u32, start: usize, end: usize) ?usize {
    var col = end;
    while (col >= start + vec_len) {
        col -= vec_len;
        const va: Vec = before[col..][0..vec_len].*;
        const vb: Vec = after[col..][0..vec_len].*;
        if (@reduce(.Or, (va ^ vb) & colour_vec) != 0) {
            return lastDiffScalar(before, after, col, col + vec_len);
        }
    }
    return lastDiffScalar(before, after, start, col);
}

fn lastDiffScalar(before: []const u32, after: []const u32, start: usize, end: usize) ?usize {
    var col = end;
    while (col > start) {
        col -= 1;
        if (differs(before[col], after[col])) return col;
    }
    return null;
}

fn narrow(value: usize) u16 {
    return @intCast(@min(value, std.math.maxInt(u16)));
}

const test_self = @This();

const panel_diff = test_self;
const test_Rect = panel_diff.Rect;

/// A 4 by 3 picture of one colour.
fn plain(pixel: u32) [12]u32 {
    return @splat(pixel);
}

test "two pictures that show the same have no box, whatever their alpha" {
    const before = plain(0xFF10_2030);
    var after = plain(0xFF10_2030);
    try std.testing.expectEqual(@as(?test_Rect, null), panel_diff.box(&before, &after, 4));
    after[5] = 0x0010_2030;
    try std.testing.expectEqual(@as(?test_Rect, null), panel_diff.box(&before, &after, 4));
}

test "one changed pixel is a box of one" {
    const before = plain(0);
    var after = plain(0);
    after[2 * 4 + 3] = 1;
    try std.testing.expectEqual(
        @as(?test_Rect, .{ .x = 3, .y = 2, .width = 1, .height = 1 }),
        panel_diff.box(&before, &after, 4),
    );
}

test "the box spans the outermost changed pixels and nothing more" {
    const before = plain(0);
    var after = plain(0);
    after[0 * 4 + 2] = 1;
    after[1 * 4 + 1] = 1;
    try std.testing.expectEqual(
        @as(?test_Rect, .{ .x = 1, .y = 0, .width = 2, .height = 2 }),
        panel_diff.box(&before, &after, 4),
    );
    after[2 * 4 + 0] = 1;
    after[2 * 4 + 3] = 1;
    try std.testing.expectEqual(@as(?test_Rect, panel_diff.whole(4, 3)), panel_diff.box(&before, &after, 4));
}

test "pictures of different lengths, or no width, have no box to compare" {
    const before = plain(0);
    const after = [_]u32{ 1, 2 };
    try std.testing.expectEqual(@as(?test_Rect, null), panel_diff.box(&before, &after, 2));
    try std.testing.expectEqual(@as(?test_Rect, null), panel_diff.box(&before, &before, 0));
}

test "the whole panel is clamped to what a rectangle can say" {
    try std.testing.expectEqual(test_Rect{ .x = 0, .y = 0, .width = 1024, .height = 600 }, panel_diff.whole(1024, 600));
    try std.testing.expectEqual(@as(u16, 65535), panel_diff.whole(70_000, 1).width);
}

test "SIMD diff handles unaligned widths, single-row changes, and middle-row widening" {
    const w: u32 = 25;
    const h: u32 = 5;
    var before: [w * h]u32 = @splat(0xFF10_2030);
    var after = before;

    // Single-row diff across vector boundary (col 7 and col 24).
    after[2 * w + 7] = 0xFF10_2031;
    after[2 * w + 24] = 0xFF10_2032;
    try std.testing.expectEqual(
        @as(?test_Rect, .{ .x = 7, .y = 2, .width = 18, .height = 1 }),
        panel_diff.box(&before, &after, w),
    );

    // Top/bottom have narrow interior diffs; middle rows widen both left and right.
    after = before;
    after[0 * w + 12] = 0xFFAA_0000;
    after[4 * w + 14] = 0xFFBB_0000;
    after[1 * w + 1] = 0xFFCC_0000;
    after[3 * w + 23] = 0xFFDD_0000;
    try std.testing.expectEqual(
        @as(?test_Rect, .{ .x = 1, .y = 0, .width = 23, .height = 5 }),
        panel_diff.box(&before, &after, w),
    );

    // Middle row hits both edges (0 and w-1) triggering early full-width exit.
    after[2 * w + 0] = 0xFFEE_0000;
    after[2 * w + 24] = 0xFFFF_0000;
    try std.testing.expectEqual(
        @as(?test_Rect, .{ .x = 0, .y = 0, .width = 25, .height = 5 }),
        panel_diff.box(&before, &after, w),
    );
}
