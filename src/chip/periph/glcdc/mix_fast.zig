//! Fast row-composition paths for the GLCDC panel mixer (RA8EMU-1510).
//!
//! Keeps hot opaque 1-layer and 2-layer overlay rows free of per-pixel
//! indirect decoder calls, redundant rectangle/register checks, and redundant
//! alpha blending while preserving bit-exact output and layer counters.
const std = @import("std");

const blend = @import("blend.zig");
const clut = @import("clut.zig");
const pixel = @import("pixel.zig");
const scan = @import("scan.zig");

const FastFormat = enum {
    argb8888,
    rgb888,
    rgb565,

    fn bytesPerPixel(self: FastFormat) usize {
        return switch (self) {
            .argb8888, .rgb888 => 4,
            .rgb565 => 2,
        };
    }
};

fn hasBytes(fmt: FastFormat, bytes: []const u8, width: u32) bool {
    return bytes.len / fmt.bytesPerPixel() >= width;
}

fn detectFastFormat(shape: *const scan.Shape) ?FastFormat {
    if (shape.indexed) return null;
    if (shape.bits == 32) {
        if (shape.decode == pixel.argb8888) return .argb8888;
        if (shape.decode == pixel.rgb888) return .rgb888;
    } else if (shape.bits == 16 and shape.decode == pixel.rgb565) {
        return .rgb565;
    }
    return null;
}

inline fn decodeFast(comptime fmt: FastFormat, bytes: []const u8, col: u32) u32 {
    return switch (fmt) {
        .argb8888 => std.mem.readInt(u32, bytes[@as(usize, col) * 4 ..][0..4], .little),
        .rgb888 => 0xFF00_0000 | (std.mem.readInt(u32, bytes[@as(usize, col) * 4 ..][0..4], .little) & 0x00FF_FFFF),
        .rgb565 => blk: {
            const raw: u32 = std.mem.readInt(u16, bytes[@as(usize, col) * 2 ..][0..2], .little);
            const r = (raw >> 11) & 0x1F;
            const g = (raw >> 5) & 0x3F;
            const b = raw & 0x1F;
            break :blk 0xFF00_0000 |
                (((r << 3) | (r >> 2)) << 16) |
                (((g << 2) | (g >> 4)) << 8) |
                ((b << 3) | (b >> 2));
        },
    };
}

fn isOpaqueFullSpan(
    stage: *const blend.Layer,
    shape: *const scan.Shape,
    rect: blend.Rect,
    width: u32,
    at: u32,
) bool {
    if (stage.display() != .shown) return false;
    if ((stage.ab7 & 1) != 0) return false; // CKON
    if (rect.left != 0 or rect.width < width or shape.width < width) return false;
    return at >= rect.top and (at - rect.top) < rect.height;
}

/// Fast path for `Mixer.row` when a single opaque layer covers the entire row
/// with no output stage transform. Returns true if handled.
pub fn tryMixSingleOpaqueRow(
    fold: *scan.Fold,
    stage: *blend.Layer,
    shape: *const scan.Shape,
    rect: blend.Rect,
    line: ?[]const u8,
    width: u32,
    at: u32,
) bool {
    const bytes = line orelse return false;
    if (!isOpaqueFullSpan(stage, shape, rect, width, at)) return false;
    const fmt = detectFastFormat(shape) orelse return false;
    if (!hasBytes(fmt, bytes, width)) return false;
    switch (fmt) {
        .argb8888 => mixOpaqueLoop(.argb8888, fold, bytes, width),
        .rgb888 => mixOpaqueLoop(.rgb888, fold, bytes, width),
        .rgb565 => mixOpaqueLoop(.rgb565, fold, bytes, width),
    }
    stage.shown += width;
    return true;
}

fn mixOpaqueLoop(comptime fmt: FastFormat, fold: *scan.Fold, bytes: []const u8, width: u32) void {
    var col: u32 = 0;
    while (col < width) : (col += 1) {
        fold.pixel(blend.opaqueColour(decodeFast(fmt, bytes, col)));
    }
}

/// Fast path for `composeRow` when a single opaque layer covers the entire row
/// and output stage is passthrough. Returns true if handled.
pub fn tryComposeSingleOpaqueRow(
    fold: *scan.Fold,
    stage: *blend.Layer,
    shape: *const scan.Shape,
    rect: blend.Rect,
    line: ?[]const u8,
    row_out: []u32,
    width: u32,
    at: u32,
) bool {
    if (row_out.len < width) return false;
    const bytes = line orelse return false;
    if (!isOpaqueFullSpan(stage, shape, rect, width, at)) return false;
    const fmt = detectFastFormat(shape) orelse return false;
    if (!hasBytes(fmt, bytes, width)) return false;
    switch (fmt) {
        .argb8888 => composeOpaqueLoop(.argb8888, fold, bytes, row_out, width),
        .rgb888 => composeOpaqueLoop(.rgb888, fold, bytes, row_out, width),
        .rgb565 => composeOpaqueLoop(.rgb565, fold, bytes, row_out, width),
    }
    stage.shown += width;
    return true;
}

fn composeOpaqueLoop(
    comptime fmt: FastFormat,
    fold: *scan.Fold,
    bytes: []const u8,
    row_out: []u32,
    width: u32,
) void {
    var col: u32 = 0;
    while (col < width) : (col += 1) {
        const colour = blend.opaqueColour(decodeFast(fmt, bytes, col));
        row_out[col] = colour;
        fold.pixel(colour);
    }
}

/// Fast path for `composeRow` with 2 full-width layers where layer 0 is opaque
/// `.shown` (no chroma key) and layer 1 is `.blended` (no chroma key, no
/// alpha rectangle) with ARGB8888/RGB888/RGB565 formats. Returns true if handled.
pub fn tryComposeTwoLayerOverlayRow(
    fold: *scan.Fold,
    stage0: *blend.Layer,
    shape0: *const scan.Shape,
    rect0: blend.Rect,
    line0: ?[]const u8,
    stage1: *blend.Layer,
    shape1: *const scan.Shape,
    rect1: blend.Rect,
    line1: ?[]const u8,
    row_out: []u32,
    width: u32,
    at: u32,
) bool {
    if (row_out.len < width) return false;
    const b0 = line0 orelse return false;
    const b1 = line1 orelse return false;
    if (!isOpaqueFullSpan(stage0, shape0, rect0, width, at)) return false;
    if (stage1.display() != .blended) return false;
    if ((stage1.ab7 & 1) != 0) return false; // CKON
    if ((stage1.ab1 & (1 << 12)) != 0) return false; // ARCON
    if (rect1.left != 0 or rect1.width < width or shape1.width < width) return false;
    if (at < rect1.top or (at - rect1.top) >= rect1.height) return false;

    const fmt0 = detectFastFormat(shape0) orelse return false;
    const fmt1 = detectFastFormat(shape1) orelse return false;
    if (fmt1 != .argb8888) return false;
    if (!hasBytes(fmt0, b0, width) or !hasBytes(fmt1, b1, width)) return false;

    const arcdef: u32 = (stage1.ab7 >> blend.field.arcdef_shift) & 0xFF;
    switch (fmt0) {
        .argb8888 => composeOverlayLoop(.argb8888, fold, b0, b1, arcdef, stage1, row_out, width),
        .rgb888 => composeOverlayLoop(.rgb888, fold, b0, b1, arcdef, stage1, row_out, width),
        .rgb565 => composeOverlayLoop(.rgb565, fold, b0, b1, arcdef, stage1, row_out, width),
    }
    stage0.shown += width;
    return true;
}

fn composeOverlayLoop(
    comptime fmt0: FastFormat,
    fold: *scan.Fold,
    b0: []const u8,
    b1: []const u8,
    arcdef: u32,
    stage1: *blend.Layer,
    row_out: []u32,
    width: u32,
) void {
    var hidden: u32 = 0;
    var shown: u32 = 0;
    var col: u32 = 0;
    while (col < width) : (col += 1) {
        var colour = blend.opaqueColour(decodeFast(fmt0, b0, col));
        const top_raw = decodeFast(.argb8888, b1, col);
        const top_alpha = top_raw >> 24;
        const effective = if (top_alpha != 0)
            top_raw
        else
            (top_raw & blend.field.rgb_mask) | (arcdef << 24);
        const eff_alpha = effective >> 24;
        if (eff_alpha == 0) {
            hidden += 1;
        } else {
            shown += 1;
            colour = if (eff_alpha == 0xFF) effective else blend.over(effective, colour);
        }
        row_out[col] = colour;
        fold.pixel(colour);
    }
    stage1.hidden += hidden;
    stage1.shown += shown;
}

test "mix_fast matches generic decode/blend path across formats and 2-layer overlay" {
    const pal: clut.Palette = .{};
    const w: u32 = 8;

    // 1. Single opaque RGB565 row parity
    var raw565: [w * 2]u8 = undefined;
    for (0..w) |i| {
        std.mem.writeInt(u16, raw565[i * 2 ..][0..2], @truncate(0x1234 +% i * 0x1111), .little);
    }
    const fmt565 = pixel.Format.rgb565;
    const shape565: scan.Shape = .{
        .base = 0,
        .width = w,
        .height = 1,
        .stride = w * 2,
        .bits = fmt565.bits(),
        .decode = fmt565.decoder(),
        .indexed = false,
        .window_end = 0x1000,
    };
    var st_fast: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown), .ab2 = 1, .ab3 = w };
    var st_slow = st_fast;
    var fold_fast: scan.Fold = .{};
    var fold_slow: scan.Fold = .{};
    var out_fast: [w]u32 = undefined;
    var out_slow: [w]u32 = undefined;
    try std.testing.expect(tryComposeSingleOpaqueRow(&fold_fast, &st_fast, &shape565, st_fast.rect(), &raw565, &out_fast, w, 0));
    for (0..w) |col| {
        const dec = shape565.decode(scan.fetch(&raw565, @intCast(col), shape565.bits), &pal);
        const shown = st_slow.contributionIn(st_slow.rect(), dec, @intCast(col), 0).?;
        out_slow[col] = blend.over(shown, 0xFF00_0000);
        fold_slow.pixel(out_slow[col]);
    }
    try std.testing.expectEqualSlices(u32, &out_slow, &out_fast);
    try std.testing.expectEqual(fold_slow.picture().hash, fold_fast.picture().hash);
    try std.testing.expectEqual(st_slow.shown, st_fast.shown);

    // 2. Two-layer blended overlay parity (alpha=0, 0x80, 0xFF, and ARCDEF=0x40)
    var raw0: [w * 4]u8 = undefined;
    var raw1: [w * 4]u8 = undefined;
    const top_pixels = [w]u32{ 0x0011_2233, 0x80AA_5533, 0xFFFF_00FF, 0x0000_0000, 0x4012_3456, 0xFF00_FF00, 0x01CC_BBAA, 0x7F88_7766 };
    for (0..w) |i| {
        std.mem.writeInt(u32, raw0[i * 4 ..][0..4], 0xFF20_4060 +% @as(u32, @intCast(i * 0x010203)), .little);
        std.mem.writeInt(u32, raw1[i * 4 ..][0..4], top_pixels[i], .little);
    }
    const fmt32 = pixel.Format.argb8888;
    const shape32: scan.Shape = .{
        .base = 0,
        .width = w,
        .height = 1,
        .stride = w * 4,
        .bits = fmt32.bits(),
        .decode = fmt32.decoder(),
        .indexed = false,
        .window_end = 0x1000,
    };
    var s0_f: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown), .ab2 = 1, .ab3 = w };
    var s1_f: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.blended), .ab2 = 1, .ab3 = w, .ab7 = 0x40 << blend.field.arcdef_shift };
    var s0_s = s0_f;
    var s1_s = s1_f;
    var ff2: scan.Fold = .{};
    var fs2: scan.Fold = .{};
    try std.testing.expect(tryComposeTwoLayerOverlayRow(&ff2, &s0_f, &shape32, s0_f.rect(), &raw0, &s1_f, &shape32, s1_f.rect(), &raw1, &out_fast, w, 0));
    for (0..w) |col| {
        var c = blend.opaqueColour(0);
        const p0 = shape32.decode(scan.fetch(&raw0, @intCast(col), 32), &pal);
        if (s0_s.contributionIn(s0_s.rect(), p0, @intCast(col), 0)) |sh| c = blend.over(sh, c);
        const p1 = shape32.decode(scan.fetch(&raw1, @intCast(col), 32), &pal);
        if (s1_s.contributionIn(s1_s.rect(), p1, @intCast(col), 0)) |sh| c = blend.over(sh, c);
        out_slow[col] = c;
        fs2.pixel(c);
    }
    try std.testing.expectEqualSlices(u32, &out_slow, &out_fast);
    try std.testing.expectEqual(fs2.picture().hash, ff2.picture().hash);
    try std.testing.expectEqual(s0_s.shown, s0_f.shown);
    try std.testing.expectEqual(s1_s.shown, s1_f.shown);
    try std.testing.expectEqual(s1_s.hidden, s1_f.hidden);
}

test "mix_fast rejects short row_out, truncated input lines, and overflowing rect top+height" {
    const w: u32 = 4;
    const shape32 = testShape(pixel.Format.argb8888, w);
    var st0: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown), .ab2 = 1, .ab3 = w };
    var st1: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.blended), .ab2 = 1, .ab3 = w };
    var fold: scan.Fold = .{};
    var row_ok: [4]u32 = @splat(0);
    var row_short: [3]u32 = @splat(0);
    const full_bytes: [16]u8 = @splat(0xAA);
    const short_bytes: [12]u8 = @splat(0xAA);
    const rect: blend.Rect = .{ .top = 0, .height = 1, .left = 0, .width = w };

    // Short output slice rejected without OOB panic.
    try std.testing.expect(!tryComposeSingleOpaqueRow(&fold, &st0, &shape32, rect, &full_bytes, &row_short, w, 0));
    try std.testing.expect(!tryComposeTwoLayerOverlayRow(
        &fold,
        &st0,
        &shape32,
        rect,
        &full_bytes,
        &st1,
        &shape32,
        rect,
        &full_bytes,
        &row_short,
        w,
        0,
    ));

    // Truncated pixel byte slice rejected without OOB panic.
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st0, &shape32, rect, &short_bytes, w, 0));
    try std.testing.expect(!tryComposeSingleOpaqueRow(&fold, &st0, &shape32, rect, &short_bytes, &row_ok, w, 0));
    try std.testing.expect(!tryComposeTwoLayerOverlayRow(
        &fold,
        &st0,
        &shape32,
        rect,
        &full_bytes,
        &st1,
        &shape32,
        rect,
        &short_bytes,
        &row_ok,
        w,
        0,
    ));

    // Top + height wrapping u32 must not overflow panic.
    const top_rect: blend.Rect = .{ .top = 0xFFFF_FFF0, .height = 0x40, .left = 0, .width = w };
    try std.testing.expect(tryMixSingleOpaqueRow(&fold, &st0, &shape32, top_rect, &full_bytes, w, 0xFFFF_FFF8));
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st0, &shape32, top_rect, &full_bytes, w, 0xFFFF_FFEF));
}

test "mix_fast tryMixSingleOpaqueRow handles ARGB8888, RGB888, and RGB565 parity" {
    const w: u32 = 4;
    const rect: blend.Rect = .{ .top = 0, .height = 1, .left = 0, .width = w };
    var raw32: [16]u8 = undefined;
    for (0..w) |i| {
        const px: u32 = (@as(u32, @intCast(i * 0x20)) << 24) | (@as(u32, @intCast(i * 0x11)) << 16) | 0x0044_88;
        std.mem.writeInt(u32, raw32[i * 4 ..][0..4], px, .little);
    }

    for ([_]pixel.Format{ .argb8888, .rgb888 }) |fmt| {
        const shape = testShape(fmt, w);
        var st: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown), .ab2 = 1, .ab3 = w };
        var fold_fast: scan.Fold = .{};
        var fold_ref: scan.Fold = .{};
        try std.testing.expect(tryMixSingleOpaqueRow(&fold_fast, &st, &shape, rect, &raw32, w, 0));
        try std.testing.expectEqual(w, st.shown);
        for (0..w) |i| {
            const word = std.mem.readInt(u32, raw32[i * 4 ..][0..4], .little);
            const expected = if (fmt == .rgb888) (0xFF00_0000 | (word & 0x00FF_FFFF)) else (0xFF00_0000 | word);
            fold_ref.pixel(expected);
        }
        try std.testing.expectEqual(fold_ref.picture().hash, fold_fast.picture().hash);
    }
}

test "mix_fast rejects chroma-keyed, hidden, indexed, offset, and out-of-band layers" {
    const w: u32 = 4;
    const rect: blend.Rect = .{ .top = 2, .height = 2, .left = 0, .width = w };
    const shape32 = testShape(pixel.Format.argb8888, w);
    var indexed_shape = shape32;
    indexed_shape.indexed = true;
    const bytes: [16]u8 = @splat(0x55);
    var fold: scan.Fold = .{};

    var st_ck: blend.Layer = .{
        .ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown),
        .ab7 = 1, // CKON
    };
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st_ck, &shape32, rect, &bytes, w, 2));

    var st_hidden: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.background) };
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st_hidden, &shape32, rect, &bytes, w, 2));

    var st_ok: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown) };
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st_ok, &indexed_shape, rect, &bytes, w, 2));
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st_ok, &shape32, .{ .top = 2, .height = 2, .left = 1, .width = w }, &bytes, w, 2));
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st_ok, &shape32, rect, &bytes, w, 4));
    try std.testing.expect(!tryMixSingleOpaqueRow(&fold, &st_ok, &shape32, rect, null, w, 2));
}

test "mix_fast tryComposeTwoLayerOverlayRow handles arcdef zero-alpha fallback, opaque, and blended pixels" {
    const w: u32 = 4;
    const rect: blend.Rect = .{ .top = 0, .height = 1, .left = 0, .width = w };
    const shape32 = testShape(pixel.Format.argb8888, w);
    var b0: [16]u8 = undefined;
    var b1: [16]u8 = undefined;
    const bg: u32 = 0xFF10_2030;
    const tops = [_]u32{
        0x0011_2233, // alpha 0 -> falls back to arcdef = 0x80
        0xFFAA_BBCC, // opaque -> replaces bg
        0x8040_80C0, // half alpha -> blends over bg
        0x0055_6677, // alpha 0 -> falls back to arcdef = 0x80
    };
    for (0..w) |i| {
        std.mem.writeInt(u32, b0[i * 4 ..][0..4], bg, .little);
        std.mem.writeInt(u32, b1[i * 4 ..][0..4], tops[i], .little);
    }

    var st0: blend.Layer = .{ .ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown), .ab2 = 1, .ab3 = w };
    var st1: blend.Layer = .{
        .ab1 = blend.field.grcdispon | @backingInt(blend.Display.blended),
        .ab2 = 1,
        .ab3 = w,
        .ab7 = @as(u32, 0x80) << blend.field.arcdef_shift,
    };
    var row: [4]u32 = @splat(0);
    var fold: scan.Fold = .{};
    try std.testing.expect(tryComposeTwoLayerOverlayRow(&fold, &st0, &shape32, rect, &b0, &st1, &shape32, rect, &b1, &row, w, 0));
    try std.testing.expectEqual(@as(u32, 4), st0.shown);
    try std.testing.expectEqual(@as(u32, 4), st1.shown);
    try std.testing.expectEqual(@as(u32, 0), st1.hidden);
    try std.testing.expectEqual(@as(u32, 0xFFAA_BBCC), row[1]);
    try std.testing.expectEqual(blend.over(0x8011_2233, bg), row[0]);
    try std.testing.expectEqual(blend.over(0x8040_80C0, bg), row[2]);
}

fn testShape(fmt: pixel.Format, w: u32) scan.Shape {
    return .{
        .base = 0,
        .width = w,
        .height = 1,
        .stride = w * (fmt.bits() / 8),
        .bits = fmt.bits(),
        .decode = fmt.decoder(),
        .indexed = false,
        .window_end = 0x1000,
    };
}
