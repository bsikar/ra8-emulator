//! Fast devirtualized row scanning and multi-row guest memory batching for GLCDC
//! `scan.zig` (`parity=exact`). Keeps hot pixel loops out of `scan.zig` so every
//! function stays compact and branch-light.
const std = @import("std");

const clut = @import("clut.zig");
const pixel = @import("pixel.zig");
const scan = @import("scan.zig");

const fnv_prime: u32 = 16777619;
const colour_sample: u32 = 64;
const batch_bytes: usize = 16_384;

inline fn fnvPixel(h: u32, colour: u32) u32 {
    var out = (h ^ (colour & 0xFF)) *% fnv_prime;
    out = (out ^ ((colour >> 8) & 0xFF)) *% fnv_prime;
    out = (out ^ ((colour >> 16) & 0xFF)) *% fnv_prime;
    out = (out ^ (colour >> 24)) *% fnv_prime;
    return out;
}

inline fn decodeRgb565(raw: u32) u32 {
    const r = (raw >> 11) & 0x1F;
    const g = (raw >> 5) & 0x3F;
    const b = raw & 0x1F;
    return 0xFF00_0000 |
        (((r << 3) | (r >> 2)) << 16) |
        (((g << 2) | (g >> 4)) << 8) |
        ((b << 3) | (b >> 2));
}

inline fn decodeArgb4444(raw: u32) u32 {
    const hi = ((raw & 0xF000) << 16) | ((raw & 0x0F00) << 12) | ((raw & 0x00F0) << 8) | ((raw & 0x000F) << 4);
    return hi | (hi >> 4);
}

inline fn foldOne(fold: *scan.Fold, h: *u32, blank: *u32, has_last: *bool, last_c: *u32, colour: u32) void {
    if (colour >> 24 == 0) blank.* += 1;
    h.* = fnvPixel(h.*, colour);
    if (fold.colours < colour_sample) {
        if (!has_last.* or last_c.* != colour) {
            has_last.* = true;
            last_c.* = colour;
            fold.noteSlow(colour);
        }
    }
}

fn rowArgb8888(fold: *scan.Fold, line: []const u8, width: u32, opaque_only: bool) void {
    var h = fold.hash;
    var blank = fold.blank;
    var has_last = fold.has_last;
    var last_c = fold.last_colour;
    const mask: u32 = if (opaque_only) 0xFF00_0000 else 0;
    var col: usize = 0;
    while (col < width) : (col += 1) {
        const raw = std.mem.readInt(u32, line[col * 4 ..][0..4], .little);
        foldOne(fold, &h, &blank, &has_last, &last_c, raw | mask);
    }
    fold.hash = h;
    fold.pixels += width;
    fold.blank = blank;
    fold.has_last = has_last;
    fold.last_colour = last_c;
}

fn row16(fold: *scan.Fold, line: []const u8, width: u32, is_rgb565: bool) void {
    var h = fold.hash;
    var blank = fold.blank;
    var has_last = fold.has_last;
    var last_c = fold.last_colour;
    var col: usize = 0;
    while (col < width) : (col += 1) {
        const raw: u32 = std.mem.readInt(u16, line[col * 2 ..][0..2], .little);
        const colour = if (is_rgb565) decodeRgb565(raw) else decodeArgb4444(raw);
        foldOne(fold, &h, &blank, &has_last, &last_c, colour);
    }
    fold.hash = h;
    fold.pixels += width;
    fold.blank = blank;
    fold.has_last = has_last;
    fold.last_colour = last_c;
}

fn rowClut8(fold: *scan.Fold, line: []const u8, width: u32, palette: *const clut.Palette) void {
    var h = fold.hash;
    var blank = fold.blank;
    var has_last = fold.has_last;
    var last_c = fold.last_colour;
    const table = &palette.planes[palette.selected];
    for (line[0..width]) |idx| {
        foldOne(fold, &h, &blank, &has_last, &last_c, table[idx]);
    }
    fold.hash = h;
    fold.pixels += width;
    fold.blank = blank;
    fold.has_last = has_last;
    fold.last_colour = last_c;
}

fn rowClut4(fold: *scan.Fold, line: []const u8, width: u32, palette: *const clut.Palette) void {
    var h = fold.hash;
    var blank = fold.blank;
    var has_last = fold.has_last;
    var last_c = fold.last_colour;
    const table = &palette.planes[palette.selected];
    const pairs = width >> 1;
    for (line[0..pairs]) |byte| {
        foldOne(fold, &h, &blank, &has_last, &last_c, table[byte >> 4]);
        foldOne(fold, &h, &blank, &has_last, &last_c, table[byte & 0x0F]);
    }
    if (width & 1 != 0) {
        foldOne(fold, &h, &blank, &has_last, &last_c, table[line[pairs] >> 4]);
    }
    fold.hash = h;
    fold.pixels += width;
    fold.blank = blank;
    fold.has_last = has_last;
    fold.last_colour = last_c;
}

/// Devirtualized fast row fold for standard GLCDC pixel formats.
/// Returns false when `line` is shorter than `shape.lineBytes()` or the format
/// uses a non-specialized decoder so caller falls back to the generic loop.
pub fn foldRow(fold: *scan.Fold, line: []const u8, shape: scan.Shape, palette: *const clut.Palette) bool {
    if (line.len < shape.lineBytes()) return false;
    if (shape.bits == 32 and shape.decode == pixel.argb8888) {
        rowArgb8888(fold, line, shape.width, false);
        return true;
    }
    if (shape.bits == 32 and shape.decode == pixel.rgb888) {
        rowArgb8888(fold, line, shape.width, true);
        return true;
    }
    if (shape.bits == 16 and shape.decode == pixel.rgb565) {
        row16(fold, line, shape.width, true);
        return true;
    }
    if (shape.bits == 16 and shape.decode == pixel.argb4444) {
        row16(fold, line, shape.width, false);
        return true;
    }
    if (shape.bits == 8 and shape.decode == pixel.indexedColour and palette.selected < clut.geometry.planes) {
        rowClut8(fold, line, shape.width, palette);
        return true;
    }
    if (shape.bits == 4 and shape.decode == pixel.indexedColour and palette.selected < clut.geometry.planes) {
        rowClut4(fold, line, shape.width, palette);
        return true;
    }
    return false;
}

fn scanRowsIndividually(
    memory: anytype,
    shape: scan.Shape,
    palette: *const clut.Palette,
    state: *scan.Fold,
    buf: []u8,
    start_row: u32,
    count: u32,
    wanted: u32,
) ?scan.Refusal {
    var r: u32 = 0;
    while (r < count) : (r += 1) {
        const row = start_row + r;
        memory.read(shape.base + row * shape.stride, buf[0..wanted]) catch return .fault;
        state.row(buf[0..wanted], shape, palette);
    }
    return null;
}

fn scanBatchChunk(
    memory: anytype,
    shape: scan.Shape,
    palette: *const clut.Palette,
    state: *scan.Fold,
    buf: []u8,
    start_row: u32,
    rows_now: u32,
    wanted: u32,
) ?scan.Refusal {
    const span = (rows_now - 1) * shape.stride + wanted;
    memory.read(shape.base + start_row * shape.stride, buf[0..span]) catch {
        return scanRowsIndividually(memory, shape, palette, state, buf, start_row, rows_now, wanted);
    };
    var r: u32 = 0;
    while (r < rows_now) : (r += 1) {
        const start: usize = @intCast(r * shape.stride);
        state.row(buf[start..][0..wanted], shape, palette);
    }
    return null;
}

/// Batched multi-row guest-memory scan for `Scanner.run`.
/// Reads up to 16 KiB per `memory.read` when `stride >= lineBytes()`, falling
/// back to exact per-row reads if stride padding crosses an unmapped gap.
pub fn scanFrame(memory: anytype, shape: scan.Shape, palette: *const clut.Palette, state: *scan.Fold) ?scan.Refusal {
    const wanted = shape.lineBytes();
    if (wanted > scan.limits.chunk) return .too_big;

    var buf: [batch_bytes]u8 = undefined;
    const can_batch = shape.stride >= wanted and shape.stride <= batch_bytes;
    var row: u32 = 0;
    while (row < shape.height) {
        const remaining = shape.height - row;
        if (can_batch and remaining > 1) {
            const max_rows: u32 = @intCast(batch_bytes / shape.stride);
            const rows_now = @min(remaining, max_rows);
            if (scanBatchChunk(memory, shape, palette, state, &buf, row, rows_now, wanted)) |why| return why;
            row += rows_now;
            continue;
        }
        if (scanRowsIndividually(memory, shape, palette, state, &buf, row, 1, wanted)) |why| return why;
        row += 1;
    }
    return null;
}
