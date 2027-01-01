//! SIMD vector dot-product and depthwise accumulation kernels for Vela int8
//! convolution. Uses 8x i16->i32 pairwise multiply-add (lowering to SSE2
//! pmaddwd / AVX2 vpmaddwd / NEON smlal) with exact precomputed weight sums
//! `sum((i - zp) * w) = sum(i * w) - zp * sum(w)` and periodic 64-bit flushing
//! so i32 lanes cannot overflow for any i8 IFM, i16 weight, or i32 zero point.
const std = @import("std");

const addr = @import("addr.zig");
const bias = @import("bias.zig");
const conv = @import("conv.zig");
const lut = @import("lut.zig");
const quant = @import("quant.zig");
const round = @import("round.zig");

pub const V4 = @Vector(4, i32);
pub const V8 = @Vector(8, i32);
pub const max_dw_vec_taps: usize = 64;
/// Each pairwise step adds two i8*i16 products (max 2*128*32768 = 8.39e6).
/// Flushing every 128 steps keeps lanes <= 1.07e9 < maxInt(i32).
const flush_steps: usize = 128;

const even_mask = [4]i32{ 0, 2, 4, 6 };
const odd_mask = [4]i32{ 1, 3, 5, 7 };

pub const LutCtx = struct {
    ofm_f: addr.Format,
    q: quant.State,
    table: *const lut.Table,
};

pub inline fn storeOut(
    p: conv.Params,
    rec: bias.Record,
    acc: i64,
    out_idx: usize,
    lut_ctx: ?LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) void {
    const scaled = round.apply(acc + rec.bias, rec.scale, rec.shift, p.rounding);
    if (lut_ctx) |ctx| {
        ofm_i32[out_idx] = lut.finalize(scaled, p.ofm_zero_point, ctx.ofm_f, ctx.q, ctx.table);
    } else {
        const clamped = std.math.clamp(scaled + p.ofm_zero_point, p.activation_min, p.activation_max);
        ofm_i8[out_idx] = @intCast(std.math.clamp(clamped, -128, 127));
    }
}

pub fn mapCoord(v: i64, upscale: conv.Upscale, limit: u32) ?usize {
    if (v < 0) return null;
    const mapped: i64 = switch (upscale) {
        .none => v,
        .nearest => v >> 1,
        .zeros => if ((v & 1) != 0) return null else v >> 1,
    };
    if (mapped >= limit) return null;
    return @intCast(mapped);
}

inline fn madd8(iv_bytes: [8]i8, wv_words: [8]i16) V4 {
    const iv: V8 = @as(@Vector(8, i8), iv_bytes);
    const wv: V8 = @as(@Vector(8, i16), wv_words);
    const prod = iv * wv;
    return @shuffle(i32, prod, undefined, even_mask) + @shuffle(i32, prod, undefined, odd_mask);
}

/// Sum of weights across a channel slice (hoisted outside spatial loops).
pub fn sumWeights(w_row: []const i16) i64 {
    var total: i64 = 0;
    for (w_row) |w| {
        total += w;
    }
    return total;
}

/// Raw int8 x int16 dot product `sum(i[c] * w[c])` without zero-point term.
pub fn rawDot1(i_row: []const i8, w_row: []const i16) i64 {
    var total: i64 = 0;
    var c: usize = 0;
    while (c + 8 <= i_row.len) {
        var acc: V4 = @splat(0);
        const end = @min(i_row.len - (i_row.len - c) % 8, c + flush_steps * 8);
        while (c < end) : (c += 8) {
            acc += madd8(i_row[c..][0..8].*, w_row[c..][0..8].*);
        }
        total += @reduce(.Add, @as(@Vector(4, i64), acc));
    }
    while (c < i_row.len) : (c += 1) {
        total += @as(i64, i_row[c]) * w_row[c];
    }
    return total;
}

/// Four-OFM-channel tiled raw dot product reusing each 8-byte IFM load 4x.
/// Uses only 4 XMM accumulators so baseline x86-64 SSE2 has zero register spills.
pub fn rawDot4(
    i_row: []const i8,
    w0: []const i16,
    w1: []const i16,
    w2: []const i16,
    w3: []const i16,
) [4]i64 {
    var total = [4]i64{ 0, 0, 0, 0 };
    const ws = [4][]const i16{ w0, w1, w2, w3 };
    var c: usize = 0;
    while (c + 8 <= i_row.len) {
        var acc = [4]V4{ @splat(0), @splat(0), @splat(0), @splat(0) };
        const end = @min(i_row.len - (i_row.len - c) % 8, c + flush_steps * 8);
        while (c < end) : (c += 8) {
            const ib = i_row[c..][0..8].*;
            inline for (0..4) |lane| {
                acc[lane] += madd8(ib, ws[lane][c..][0..8].*);
            }
        }
        inline for (0..4) |lane| {
            total[lane] += @reduce(.Add, @as(@Vector(4, i64), acc[lane]));
        }
    }
    while (c < i_row.len) : (c += 1) {
        const iv: i64 = i_row[c];
        inline for (0..4) |lane| {
            total[lane] += iv * ws[lane][c];
        }
    }
    return total;
}

/// Execute depthwise convolution with 8-channel SIMD tiling and scalar tail.
pub fn runDepthwise(
    p: conv.Params,
    ifm: []const i8,
    ohwi: []const i16,
    records: []const u8,
    taps: usize,
    lut_ctx: ?LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) conv.Error!void {
    var o: usize = 0;
    if (taps <= max_dw_vec_taps) {
        while (o + 8 <= p.ofm.depth) : (o += 8) {
            try runDepthwiseGroup8(p, ifm, ohwi, records, taps, o, lut_ctx, ofm_i8, ofm_i32);
        }
    }
    while (o < p.ofm.depth) : (o += 1) {
        try runDepthwiseScalarChannel(p, ifm, ohwi, records, taps, o, lut_ctx, ofm_i8, ofm_i32);
    }
}

fn runDepthwiseGroup8(
    p: conv.Params,
    ifm: []const i8,
    ohwi: []const i16,
    records: []const u8,
    taps: usize,
    o: usize,
    lut_ctx: ?LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) conv.Error!void {
    var recs: [8]bias.Record = undefined;
    var w_pack: [max_dw_vec_taps]V8 = undefined;
    var zp_totals: [8]i64 = undefined;
    for (0..8) |lane| {
        recs[lane] = conv.channelRecord(p, records, o + lane) orelse return error.MissingRecord;
        const w_slice = ohwi[(o + lane) * taps ..][0..taps];
        zp_totals[lane] = @as(i64, p.ifm_zero_point) * sumWeights(w_slice);
    }
    for (0..taps) |k| {
        var arr: [8]i32 = undefined;
        for (0..8) |lane| {
            arr[lane] = ohwi[(o + lane) * taps + k];
        }
        w_pack[k] = arr;
    }
    runDepthwiseTile8(p, ifm, w_pack[0..taps], recs, zp_totals, o, lut_ctx, ofm_i8, ofm_i32);
}

fn runDepthwiseScalarChannel(
    p: conv.Params,
    ifm: []const i8,
    ohwi: []const i16,
    records: []const u8,
    taps: usize,
    o: usize,
    lut_ctx: ?LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) conv.Error!void {
    const rec = conv.channelRecord(p, records, o) orelse return error.MissingRecord;
    const weights = ohwi[o * taps ..][0..taps];
    for (0..p.ofm.height) |y| {
        for (0..p.ofm.width) |x| {
            const acc = accumulateDepthwiseScalar(p, ifm, weights, @intCast(y), @intCast(x), o);
            const out_idx = (y * p.ofm.width + x) * p.ofm.depth + o;
            storeOut(p, rec, acc, out_idx, lut_ctx, ofm_i8, ofm_i32);
        }
    }
}

fn runDepthwiseTile8(
    p: conv.Params,
    ifm: []const i8,
    w_pack: []const V8,
    recs: [8]bias.Record,
    zp_totals: [8]i64,
    o_base: usize,
    lut_ctx: ?LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) void {
    const depth = p.ifm.depth;
    for (0..p.ofm.height) |y| {
        const base_y = @as(i64, @intCast(y)) * p.stride_y - p.pad_top;
        const y_interior = p.upscale == .none and base_y >= 0 and base_y + p.kernel_height <= p.ifm.height;
        for (0..p.ofm.width) |x| {
            const base_x = @as(i64, @intCast(x)) * p.stride_x - p.pad_left;
            const out_base = (y * p.ofm.width + x) * depth + o_base;
            const interior = y_interior and base_x >= 0 and base_x + p.kernel_width <= p.ifm.width;
            storeDwPixel8(
                p,
                ifm,
                w_pack,
                recs,
                zp_totals,
                base_y,
                base_x,
                interior,
                o_base,
                out_base,
                lut_ctx,
                ofm_i8,
                ofm_i32,
            );
        }
    }
}

inline fn storeDwPixel8(
    p: conv.Params,
    ifm: []const i8,
    w_pack: []const V8,
    recs: [8]bias.Record,
    zp_totals: [8]i64,
    base_y: i64,
    base_x: i64,
    interior: bool,
    o_base: usize,
    out_base: usize,
    lut_ctx: ?LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) void {
    if (interior) {
        const dot_arr: [8]i32 = accumDwInterior8(p, ifm, w_pack, @intCast(base_y), @intCast(base_x), o_base);
        for (0..8) |lane| {
            const acc = @as(i64, dot_arr[lane]) - zp_totals[lane];
            storeOut(p, recs[lane], acc, out_base + lane, lut_ctx, ofm_i8, ofm_i32);
        }
        return;
    }
    const b = accumDwBorder8(p, ifm, w_pack, base_y, base_x, o_base);
    const dot_arr: [8]i32 = b.dot;
    const wsum_arr: [8]i32 = b.wsum;
    const zp: i64 = p.ifm_zero_point;
    for (0..8) |lane| {
        const acc = @as(i64, dot_arr[lane]) - zp * @as(i64, wsum_arr[lane]);
        storeOut(p, recs[lane], acc, out_base + lane, lut_ctx, ofm_i8, ofm_i32);
    }
}

fn accumDwInterior8(
    p: conv.Params,
    ifm: []const i8,
    w_pack: []const V8,
    iy0: usize,
    ix0: usize,
    o_base: usize,
) V8 {
    var dot_v: V8 = @splat(0);
    for (0..p.kernel_height) |ky| {
        const row_pix = (iy0 + ky) * p.ifm.width + ix0;
        const k_row = ky * p.kernel_width;
        for (0..p.kernel_width) |kx| {
            const pixel = (row_pix + kx) * p.ifm.depth + o_base;
            const iv: V8 = @as(@Vector(8, i8), ifm[pixel..][0..8].*);
            dot_v += iv * w_pack[k_row + kx];
        }
    }
    return dot_v;
}

const DwBorder8 = struct { dot: V8, wsum: V8 };

fn accumDwBorder8(
    p: conv.Params,
    ifm: []const i8,
    w_pack: []const V8,
    base_y: i64,
    base_x: i64,
    o_base: usize,
) DwBorder8 {
    var dot_v: V8 = @splat(0);
    var wsum_v: V8 = @splat(0);
    for (0..p.kernel_height) |ky| {
        const iy = mapCoord(base_y + @as(i64, @intCast(ky)), p.upscale, p.ifm.height) orelse continue;
        const k_row = ky * p.kernel_width;
        for (0..p.kernel_width) |kx| {
            const ix = mapCoord(base_x + @as(i64, @intCast(kx)), p.upscale, p.ifm.width) orelse continue;
            const pixel = (iy * p.ifm.width + ix) * p.ifm.depth + o_base;
            const iv: V8 = @as(@Vector(8, i8), ifm[pixel..][0..8].*);
            const wv = w_pack[k_row + kx];
            dot_v += iv * wv;
            wsum_v += wv;
        }
    }
    return .{ .dot = dot_v, .wsum = wsum_v };
}

fn accumulateDepthwiseScalar(p: conv.Params, ifm: []const i8, weights: []const i16, y: u32, x: u32, o: usize) i64 {
    var acc: i64 = 0;
    const zp = p.ifm_zero_point;
    const base_y = @as(i64, y) * p.stride_y - p.pad_top;
    const base_x = @as(i64, x) * p.stride_x - p.pad_left;
    for (0..p.kernel_height) |ky| {
        const iy = mapCoord(base_y + @as(i64, @intCast(ky)), p.upscale, p.ifm.height) orelse continue;
        for (0..p.kernel_width) |kx| {
            const ix = mapCoord(base_x + @as(i64, @intCast(kx)), p.upscale, p.ifm.width) orelse continue;
            const pixel = (iy * p.ifm.width + ix) * p.ifm.depth;
            acc += (@as(i64, ifm[pixel + o]) - zp) * weights[ky * p.kernel_width + kx];
        }
    }
    return acc;
}
