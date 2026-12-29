//! The int8 convolution datapath: what NPU_OP_CONV and NPU_OP_DEPTHWISE
//! compute for one OFM, once weights are in OHWI order and per-channel
//! scale-and-bias records are in hand. Supports optional 2x IFM upscaling
//! (nearest or zero-insertion for transposed conv), int8/int32 outputs and
//! SHRAM LUT activations.
const std = @import("std");

const addr = @import("addr.zig");
const bias = @import("bias.zig");
const conv_simd = @import("conv_simd.zig");
const lut = @import("lut.zig");
const quant = @import("quant.zig");
const round = @import("round.zig");

const chip_root = @import("../../../root.zig");

pub const Error = error{ BadShape, MissingRecord };

/// Ceiling on IFM, OFM, and weight tensor elements (16M i32 OFM = 64 MiB).
pub const max_elements: usize = 16 * 1024 * 1024;

pub const Upscale = enum(u2) {
    none = 0,
    nearest = 1,
    zeros = 2,
};

pub const Shape = struct {
    height: u32,
    width: u32,
    depth: u32,

    pub fn checkedLen(self: Shape) ?usize {
        const hw = std.math.mul(usize, self.height, self.width) catch return null;
        return std.math.mul(usize, hw, self.depth) catch return null;
    }

    pub fn len(self: Shape) usize {
        return self.checkedLen().?;
    }
};

pub const Params = struct {
    ifm: Shape,
    ofm: Shape,
    kernel_height: u32,
    kernel_width: u32,
    stride_x: u32 = 1,
    stride_y: u32 = 1,
    pad_top: u32 = 0,
    pad_left: u32 = 0,
    ifm_zero_point: i32,
    ofm_zero_point: i32,
    rounding: round.Rounding = .double,
    activation_min: i32 = -128,
    activation_max: i32 = 127,
    depthwise: bool = false,
    upscale: Upscale = .none,
    global_scale: ?bias.Record = null,
    acc_format: u16 = 0,
};

/// Resolve one output channel's bias/scale/shift record (global-scale aware).
pub fn channelRecord(p: Params, records: []const u8, channel: usize) ?bias.Record {
    if (p.global_scale) |gs| {
        const b: i40 = if (records.len > 0) (bias.at(records, channel) orelse return null).bias else 0;
        return .{ .bias = b, .scale = gs.scale, .shift = gs.shift };
    }
    return bias.at(records, channel);
}

fn checkedShapeLen(s: Shape) Error!usize {
    if (s.height > max_elements or s.width > max_elements or s.depth > max_elements) return error.BadShape;
    const len = s.checkedLen() orelse return error.BadShape;
    if (len > max_elements) return error.BadShape;
    return len;
}

fn checkedWeightTaps(p: Params) Error!struct { taps: usize, ohwi: usize } {
    if (p.kernel_height > max_elements or p.kernel_width > max_elements) return error.BadShape;
    const khw = std.math.mul(usize, p.kernel_height, p.kernel_width) catch return error.BadShape;
    const taps = std.math.mul(usize, khw, if (p.depthwise) 1 else p.ifm.depth) catch return error.BadShape;
    const ohwi = std.math.mul(usize, taps, p.ofm.depth) catch return error.BadShape;
    if (ohwi > max_elements) return error.BadShape;
    return .{ .taps = taps, .ohwi = ohwi };
}

fn validateCommon(p: Params, ifm_len: usize, ofm_len: usize, ohwi_len: usize) Error!usize {
    const expected_ifm = try checkedShapeLen(p.ifm);
    const expected_ofm = try checkedShapeLen(p.ofm);
    const w = try checkedWeightTaps(p);
    if (ifm_len != expected_ifm or ofm_len != expected_ofm or ohwi_len != w.ohwi) return error.BadShape;
    if (p.stride_x == 0 or p.stride_y == 0) return error.BadShape;
    if (p.depthwise and p.ifm.depth != p.ofm.depth) return error.BadShape;
    return w.taps;
}

/// Run an int8->int8 convolution with no LUT activation.
pub fn run(p: Params, ifm: []const i8, ohwi: []const i16, records: []const u8, ofm: []i8) Error!void {
    const taps = try validateCommon(p, ifm.len, ofm.len, ohwi.len);
    if (p.activation_min > p.activation_max) return error.BadShape;
    if (p.depthwise) {
        try conv_simd.runDepthwise(p, ifm, ohwi, records, taps, null, ofm, &.{});
        return;
    }
    try runStandard(p, ifm, ohwi, records, taps, null, ofm, &.{});
}

/// Run a convolution writing finalized i32 values (i8 or i32 OFM) with LUT support.
pub fn runWithLut(
    p: Params,
    ifm: []const i8,
    ohwi: []const i16,
    records: []const u8,
    ofm_f: addr.Format,
    q: quant.State,
    table: *const lut.Table,
    ofm: []i32,
) Error!void {
    const taps = try validateCommon(p, ifm.len, ofm.len, ohwi.len);
    if (ofm_f.size == 1 and p.activation_min > p.activation_max) return error.BadShape;
    const ctx = conv_simd.LutCtx{ .ofm_f = ofm_f, .q = q, .table = table };
    if (p.depthwise) {
        try conv_simd.runDepthwise(p, ifm, ohwi, records, taps, ctx, &.{}, ofm);
        return;
    }
    try runStandard(p, ifm, ohwi, records, taps, ctx, &.{}, ofm);
}

fn runStandard(
    p: Params,
    ifm: []const i8,
    ohwi: []const i16,
    records: []const u8,
    taps: usize,
    lut_ctx: ?conv_simd.LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) Error!void {
    var o: usize = 0;
    while (p.ofm.depth - o >= 4) : (o += 4) {
        const recs = [4]bias.Record{
            channelRecord(p, records, o) orelse return error.MissingRecord,
            channelRecord(p, records, o + 1) orelse return error.MissingRecord,
            channelRecord(p, records, o + 2) orelse return error.MissingRecord,
            channelRecord(p, records, o + 3) orelse return error.MissingRecord,
        };
        const ws = [4][]const i16{
            ohwi[o * taps ..][0..taps],
            ohwi[(o + 1) * taps ..][0..taps],
            ohwi[(o + 2) * taps ..][0..taps],
            ohwi[(o + 3) * taps ..][0..taps],
        };
        runStandardTile4(p, ifm, ws, recs, o, lut_ctx, ofm_i8, ofm_i32);
    }
    while (o < p.ofm.depth) : (o += 1) {
        const rec = channelRecord(p, records, o) orelse return error.MissingRecord;
        const weights = ohwi[o * taps ..][0..taps];
        const zp_total = @as(i64, p.ifm_zero_point) * conv_simd.sumWeights(weights);
        for (0..p.ofm.height) |y| {
            for (0..p.ofm.width) |x| {
                const acc = accumulate1(p, ifm, weights, zp_total, @intCast(y), @intCast(x));
                const out_idx = (y * p.ofm.width + x) * p.ofm.depth + o;
                conv_simd.storeOut(p, rec, acc, out_idx, lut_ctx, ofm_i8, ofm_i32);
            }
        }
    }
}

fn runStandardTile4(
    p: Params,
    ifm: []const i8,
    ws: [4][]const i16,
    recs: [4]bias.Record,
    o: usize,
    lut_ctx: ?conv_simd.LutCtx,
    ofm_i8: []i8,
    ofm_i32: []i32,
) void {
    const zp: i64 = p.ifm_zero_point;
    const zp_totals = [4]i64{
        zp * conv_simd.sumWeights(ws[0]),
        zp * conv_simd.sumWeights(ws[1]),
        zp * conv_simd.sumWeights(ws[2]),
        zp * conv_simd.sumWeights(ws[3]),
    };
    const pointwise = p.kernel_height == 1 and p.kernel_width == 1 and p.upscale == .none;
    for (0..p.ofm.height) |y| {
        const row_base = y * p.ofm.width;
        for (0..p.ofm.width) |x| {
            const accs = if (pointwise)
                accumulatePointwise4(p, ifm, ws, zp_totals, @intCast(y), @intCast(x))
            else
                accumulate4(p, ifm, ws, zp_totals, @intCast(y), @intCast(x));
            const out_base = (row_base + x) * p.ofm.depth + o;
            inline for (0..4) |lane| {
                conv_simd.storeOut(p, recs[lane], accs[lane], out_base + lane, lut_ctx, ofm_i8, ofm_i32);
            }
        }
    }
}

fn accumulatePointwise4(p: Params, ifm: []const i8, ws: [4][]const i16, zp_totals: [4]i64, y: u32, x: u32) [4]i64 {
    const iy = @as(i64, y) * p.stride_y - p.pad_top;
    const ix = @as(i64, x) * p.stride_x - p.pad_left;
    if (iy < 0 or ix < 0 or iy >= p.ifm.height or ix >= p.ifm.width) return .{ 0, 0, 0, 0 };
    const pixel = (@as(usize, @intCast(iy)) * p.ifm.width + @as(usize, @intCast(ix))) * p.ifm.depth;
    var d = conv_simd.rawDot4(ifm[pixel..][0..p.ifm.depth], ws[0], ws[1], ws[2], ws[3]);
    inline for (0..4) |lane| {
        d[lane] -= zp_totals[lane];
    }
    return d;
}

fn accumulate4(p: Params, ifm: []const i8, ws: [4][]const i16, zp_totals: [4]i64, y: u32, x: u32) [4]i64 {
    const base_y = @as(i64, y) * p.stride_y - p.pad_top;
    const base_x = @as(i64, x) * p.stride_x - p.pad_left;
    const interior = p.upscale == .none and
        base_y >= 0 and base_y + p.kernel_height <= p.ifm.height and
        base_x >= 0 and base_x + p.kernel_width <= p.ifm.width;
    if (interior) {
        return accum4Interior(p, ifm, ws, zp_totals, @intCast(base_y), @intCast(base_x));
    }
    var acc = [4]i64{ 0, 0, 0, 0 };
    const ifm_d = p.ifm.depth;
    const zp: i64 = p.ifm_zero_point;
    for (0..p.kernel_height) |ky| {
        const iy = conv_simd.mapCoord(base_y + @as(i64, @intCast(ky)), p.upscale, p.ifm.height) orelse continue;
        for (0..p.kernel_width) |kx| {
            const ix = conv_simd.mapCoord(base_x + @as(i64, @intCast(kx)), p.upscale, p.ifm.width) orelse continue;
            const pixel = (iy * p.ifm.width + ix) * ifm_d;
            const k_off = (ky * p.kernel_width + kx) * ifm_d;
            const d = conv_simd.rawDot4(
                ifm[pixel..][0..ifm_d],
                ws[0][k_off..][0..ifm_d],
                ws[1][k_off..][0..ifm_d],
                ws[2][k_off..][0..ifm_d],
                ws[3][k_off..][0..ifm_d],
            );
            inline for (0..4) |lane| {
                acc[lane] += d[lane] - zp * conv_simd.sumWeights(ws[lane][k_off..][0..ifm_d]);
            }
        }
    }
    return acc;
}

fn accum4Interior(p: Params, ifm: []const i8, ws: [4][]const i16, zp_totals: [4]i64, iy0: usize, ix0: usize) [4]i64 {
    var acc = [4]i64{ -zp_totals[0], -zp_totals[1], -zp_totals[2], -zp_totals[3] };
    const ifm_d = p.ifm.depth;
    for (0..p.kernel_height) |ky| {
        const row_pix = (iy0 + ky) * p.ifm.width + ix0;
        for (0..p.kernel_width) |kx| {
            const pixel = (row_pix + kx) * ifm_d;
            const k_off = (ky * p.kernel_width + kx) * ifm_d;
            const d = conv_simd.rawDot4(
                ifm[pixel..][0..ifm_d],
                ws[0][k_off..][0..ifm_d],
                ws[1][k_off..][0..ifm_d],
                ws[2][k_off..][0..ifm_d],
                ws[3][k_off..][0..ifm_d],
            );
            inline for (0..4) |lane| {
                acc[lane] += d[lane];
            }
        }
    }
    return acc;
}

fn accumulate1(p: Params, ifm: []const i8, weights: []const i16, zp_total: i64, y: u32, x: u32) i64 {
    const base_y = @as(i64, y) * p.stride_y - p.pad_top;
    const base_x = @as(i64, x) * p.stride_x - p.pad_left;
    const ifm_d = p.ifm.depth;
    const interior = p.upscale == .none and
        base_y >= 0 and base_y + p.kernel_height <= p.ifm.height and
        base_x >= 0 and base_x + p.kernel_width <= p.ifm.width;
    if (interior) {
        var acc: i64 = -zp_total;
        const iy0: usize = @intCast(base_y);
        const ix0: usize = @intCast(base_x);
        for (0..p.kernel_height) |ky| {
            const row_pix = (iy0 + ky) * p.ifm.width + ix0;
            for (0..p.kernel_width) |kx| {
                const pixel = (row_pix + kx) * ifm_d;
                const k_off = (ky * p.kernel_width + kx) * ifm_d;
                acc += conv_simd.rawDot1(ifm[pixel..][0..ifm_d], weights[k_off..][0..ifm_d]);
            }
        }
        return acc;
    }
    var acc: i64 = 0;
    const zp: i64 = p.ifm_zero_point;
    for (0..p.kernel_height) |ky| {
        const iy = conv_simd.mapCoord(base_y + @as(i64, @intCast(ky)), p.upscale, p.ifm.height) orelse continue;
        for (0..p.kernel_width) |kx| {
            const ix = conv_simd.mapCoord(base_x + @as(i64, @intCast(kx)), p.upscale, p.ifm.width) orelse continue;
            const pixel = (iy * p.ifm.width + ix) * ifm_d;
            const k_off = (ky * p.kernel_width + kx) * ifm_d;
            const w_row = weights[k_off..][0..ifm_d];
            acc += conv_simd.rawDot1(ifm[pixel..][0..ifm_d], w_row) - zp * conv_simd.sumWeights(w_row);
        }
    }
    return acc;
}

const npu_vela = chip_root.periph.npu.vela;

const conv = npu_vela.conv;

fn bytes(comptime hex: []const u8) [hex.len / 2]u8 {
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| @panic(@errorName(err));
    return out;
}

const scales = bytes("d605000000e823385327d10a000000df8793742870f6ffffff255fee73264405" ++
    "000000335b42432626fbffffffb6555d" ++
    "6128f7000000000175c74e2600000000");

const weight_stream = bytes("680150f11d2c98615f4f1fff6e4e1e5eed5cccbbab7bcb8a4a2a9a491908d8b7" ++
    "5717571656d80030d8f7f8a6c00b4afc" ++
    "a60780113f1eed57008003710d42a47e6b53c98183d437004070830d9652fb7a00000200fffff33f80ffffffffffffff");

const ifm_bytes = bytes("cd47e21bf735d896cb211e7bbeec729c33756a2d64b2412c017e58b57b5adf32" ++
    "48b8c2aff674e3d76cf08f2743f07280" ++
    "5dc24cf82642651b23ee8db09d489cafb939cfff2e0dfbe271b34babfa24cac6ab83c3b1266b8636e71476e69e5163c3" ++
    "1522a18385251e781935f793d61730d1a06bba84e8832898cfd638612d10ba29");

const ofm_bytes = bytes("e116e403f4134a0a800cf28b3aece3db0cc1d4146ca0f63abf197f1217ede6db" ++
    "7f043680170c50e71780c31c3849063a" ++
    "ec0530d8fa49db230732248ebe2f4bf7017f272fcee2e78b1e047f00eb7fef0a70e302f4eef54fcd00561f1e8020fd14");

const params = conv.Params{
    .ifm = .{ .height = 4, .width = 4, .depth = 8 },
    .ofm = .{ .height = 4, .width = 4, .depth = 6 },
    .kernel_height = 1,
    .kernel_width = 1,
    .ifm_zero_point = -5,
    .ofm_zero_point = 7,
};

test "a Vela-compiled 1x1 convolution gives TFLite Micro's output" {
    const gpa = std.testing.allocator;
    const stream = try npu_vela.weights.decode(gpa, &weight_stream);
    defer gpa.free(stream);
    // Vela's command stream sets KERNEL_STRIDE b2 (part-kernel-first) and
    // an OFM block depth of 8 for this op.
    const layout = npu_vela.order.Layout{
        .ofm_depth = 6,
        .kernel_height = 1,
        .kernel_width = 1,
        .ifm_depth = 8,
        .ofm_block_depth = 8,
        .traversal = .part_kernel_first,
    };
    var ohwi: [48]i16 = undefined;
    try npu_vela.order.unpack(layout, stream, &ohwi);
    var ofm: [96]i8 = undefined;
    try conv.run(params, @ptrCast(&ifm_bytes), &ohwi, &scales, &ofm);
    try std.testing.expectEqualSlices(u8, &ofm_bytes, @ptrCast(&ofm));
}

/// One channel, scale 1.0 (2^30 with shift 30), no bias: the OFM is the
/// raw accumulator plus the zero point, so padding and stride show plainly.
fn unitRecord() [10]u8 {
    var r = @as([10]u8, @splat(0));
    std.mem.writeInt(u32, r[5..9], 1 << 30, .little);
    r[9] = 30;
    return r;
}

test "padded taps read the zero point and add nothing" {
    const record = unitRecord();
    const p = conv.Params{
        .ifm = .{ .height = 2, .width = 2, .depth = 1 },
        .ofm = .{ .height = 2, .width = 2, .depth = 1 },
        .kernel_height = 2,
        .kernel_width = 2,
        .pad_top = 1,
        .pad_left = 1,
        .ifm_zero_point = 1,
        .ofm_zero_point = 0,
    };
    const ifm = [_]i8{ 2, 3, 4, 5 };
    const weights = [_]i16{ 1, 1, 1, 1 };
    var ofm: [4]i8 = undefined;
    try conv.run(p, &ifm, &weights, &record, &ofm);
    // Each output sums the (ifm - 1) values its 2x2 window covers.
    try std.testing.expectEqualSlices(i8, &.{ 1, 3, 4, 10 }, &ofm);
}

test "stride skips IFM pixels and the activation range clamps" {
    const record = unitRecord();
    var p = conv.Params{
        .ifm = .{ .height = 1, .width = 4, .depth = 1 },
        .ofm = .{ .height = 1, .width = 2, .depth = 1 },
        .kernel_height = 1,
        .kernel_width = 1,
        .stride_x = 2,
        .ifm_zero_point = 0,
        .ofm_zero_point = 0,
    };
    const ifm = [_]i8{ 10, 99, -20, 99 };
    var ofm: [2]i8 = undefined;
    try conv.run(p, &ifm, &.{3}, &record, &ofm);
    try std.testing.expectEqualSlices(i8, &.{ 30, -60 }, &ofm);
    p.activation_min = -10;
    p.activation_max = 20;
    try conv.run(p, &ifm, &.{3}, &record, &ofm);
    try std.testing.expectEqualSlices(i8, &.{ 20, -10 }, &ofm);
}

test "mismatched buffers and missing records are refused" {
    var ofm: [96]i8 = undefined;
    const ohwi = @as([48]i16, @splat(0));
    try std.testing.expectError(error.BadShape, conv.run(params, @ptrCast(ifm_bytes[0..127]), &ohwi, &scales, &ofm));
    try std.testing.expectError(
        error.MissingRecord,
        conv.run(params, @ptrCast(&ifm_bytes), &ohwi, scales[0..50], &ofm),
    );
}

test "a depthwise conv sums each channel only into its own OFM channel" {
    var records: [20]u8 = undefined;
    const unit = unitRecord();
    @memcpy(records[0..10], &unit);
    @memcpy(records[10..20], &unit);
    const p = conv.Params{
        .ifm = .{ .height = 1, .width = 2, .depth = 2 },
        .ofm = .{ .height = 1, .width = 1, .depth = 2 },
        .kernel_height = 1,
        .kernel_width = 2,
        .ifm_zero_point = 0,
        .ofm_zero_point = 0,
        .depthwise = true,
    };
    // Pixels (1, 2) and (2, 3); channel 0 weights (3, 4), channel 1 (5, 6).
    const ifm = [_]i8{ 1, 2, 2, 3 };
    const weights = [_]i16{ 3, 4, 5, 6 };
    var ofm: [2]i8 = undefined;
    try conv.run(p, &ifm, &weights, &records, &ofm);
    try std.testing.expectEqualSlices(i8, &.{ 1 * 3 + 2 * 4, 2 * 5 + 3 * 6 }, &ofm);
}

test "a depthwise conv needs as many OFM channels as IFM channels" {
    const record = unitRecord();
    const p = conv.Params{
        .ifm = .{ .height = 1, .width = 1, .depth = 2 },
        .ofm = .{ .height = 1, .width = 1, .depth = 1 },
        .kernel_height = 1,
        .kernel_width = 1,
        .ifm_zero_point = 0,
        .ofm_zero_point = 0,
        .depthwise = true,
    };
    var ofm: [1]i8 = undefined;
    try std.testing.expectError(error.BadShape, conv.run(p, &.{ 1, 2 }, &.{1}, &record, &ofm));
}

test "SIMD tiled conv2d and depthwise match scalar reference with extreme i16 weights and non-multiple depths" {
    const gpa = std.testing.allocator;
    // Standard 3x3 padded conv with ifm_d=37 (16+16+5 tail) and ofm_d=19 (4*4+3 tail)
    {
        const p = conv.Params{
            .ifm = .{ .height = 5, .width = 5, .depth = 37 },
            .ofm = .{ .height = 5, .width = 5, .depth = 19 },
            .kernel_height = 3,
            .kernel_width = 3,
            .pad_top = 1,
            .pad_left = 1,
            .ifm_zero_point = -117,
            .ofm_zero_point = 19,
        };
        const ifm = try gpa.alloc(i8, p.ifm.len());
        defer gpa.free(ifm);
        for (ifm, 0..) |*v, i| {
            v.* = @bitCast(@as(u8, @truncate(i *% 67 +% 3)));
        }
        const taps: usize = 9 * p.ifm.depth;
        const ohwi = try gpa.alloc(i16, @as(usize, p.ofm.depth) * taps);
        defer gpa.free(ohwi);
        for (ohwi, 0..) |*v, i| {
            v.* = if (i % 7 == 0) 32767 else if (i % 11 == 0) -32768 else @as(i16, @intCast(@as(i32, @intCast(i % 511)) - 255));
        }
        var recs: [19 * 10]u8 = undefined;
        for (0..19) |o| {
            @memcpy(recs[o * 10 ..][0..10], &unitRecord());
        }
        const got = try gpa.alloc(i8, p.ofm.len());
        defer gpa.free(got);
        try conv.run(p, ifm, ohwi, &recs, got);

        for (0..p.ofm.depth) |o| {
            const rec = bias.at(&recs, o).?;
            for (0..p.ofm.height) |y| {
                for (0..p.ofm.width) |x| {
                    var ref: i64 = rec.bias;
                    for (0..3) |ky| {
                        const iy = @as(i64, @intCast(y)) - 1 + @as(i64, @intCast(ky));
                        if (iy < 0 or iy >= p.ifm.height) continue;
                        for (0..3) |kx| {
                            const ix = @as(i64, @intCast(x)) - 1 + @as(i64, @intCast(kx));
                            if (ix < 0 or ix >= p.ifm.width) continue;
                            const pix = (@as(usize, @intCast(iy)) * p.ifm.width + @as(usize, @intCast(ix))) * p.ifm.depth;
                            const k_off = (ky * 3 + kx) * p.ifm.depth;
                            for (0..p.ifm.depth) |c| {
                                ref += (@as(i64, ifm[pix + c]) - p.ifm_zero_point) * ohwi[o * taps + k_off + c];
                            }
                        }
                    }
                    const sc = round.apply(ref, rec.scale, rec.shift, p.rounding) + p.ofm_zero_point;
                    const expected: i8 = @intCast(std.math.clamp(sc, -128, 127));
                    try std.testing.expectEqual(expected, got[(y * p.ofm.width + x) * p.ofm.depth + o]);
                }
            }
        }
    }
    // Depthwise 3x3 padded conv with depth=35 (16+16+3 tail)
    {
        const p = conv.Params{
            .ifm = .{ .height = 5, .width = 5, .depth = 35 },
            .ofm = .{ .height = 5, .width = 5, .depth = 35 },
            .kernel_height = 3,
            .kernel_width = 3,
            .pad_top = 1,
            .pad_left = 1,
            .ifm_zero_point = -95,
            .ofm_zero_point = 11,
            .depthwise = true,
        };
        const ifm = try gpa.alloc(i8, p.ifm.len());
        defer gpa.free(ifm);
        for (ifm, 0..) |*v, i| {
            v.* = @bitCast(@as(u8, @truncate(i *% 53 +% 9)));
        }
        const ohwi = try gpa.alloc(i16, @as(usize, p.ofm.depth) * 9);
        defer gpa.free(ohwi);
        for (ohwi, 0..) |*v, i| {
            v.* = if (i % 5 == 0) 32767 else if (i % 9 == 0) -32768 else @as(i16, @intCast(@as(i32, @intCast(i % 257)) - 128));
        }
        var recs: [35 * 10]u8 = undefined;
        for (0..35) |o| {
            @memcpy(recs[o * 10 ..][0..10], &unitRecord());
        }
        const got = try gpa.alloc(i8, p.ofm.len());
        defer gpa.free(got);
        try conv.run(p, ifm, ohwi, &recs, got);

        for (0..p.ofm.depth) |o| {
            const rec = bias.at(&recs, o).?;
            for (0..p.ofm.height) |y| {
                for (0..p.ofm.width) |x| {
                    var ref: i64 = rec.bias;
                    for (0..3) |ky| {
                        const iy = @as(i64, @intCast(y)) - 1 + @as(i64, @intCast(ky));
                        if (iy < 0 or iy >= p.ifm.height) continue;
                        for (0..3) |kx| {
                            const ix = @as(i64, @intCast(x)) - 1 + @as(i64, @intCast(kx));
                            if (ix < 0 or ix >= p.ifm.width) continue;
                            const pix = (@as(usize, @intCast(iy)) * p.ifm.width + @as(usize, @intCast(ix))) * p.ifm.depth;
                            ref += (@as(i64, ifm[pix + o]) - p.ifm_zero_point) * ohwi[o * 9 + ky * 3 + kx];
                        }
                    }
                    const sc = round.apply(ref, rec.scale, rec.shift, p.rounding) + p.ofm_zero_point;
                    const expected: i8 = @intCast(std.math.clamp(sc, -128, 127));
                    try std.testing.expectEqual(expected, got[(y * p.ofm.width + x) * p.ofm.depth + o]);
                }
            }
        }
    }
}

test "adversarial max-u16 and max-u32 tensor shapes fail validation cleanly" {
    const max32 = std.math.maxInt(u32);
    const huge_u32 = conv.Shape{ .height = max32, .width = max32, .depth = max32 };
    try std.testing.expectEqual(@as(?usize, null), huge_u32.checkedLen());

    const p_u16 = conv.Params{
        .ifm = .{ .height = 65536, .width = 65536, .depth = 65536 },
        .ofm = .{ .height = 65536, .width = 65536, .depth = 65536 },
        .kernel_height = 65536,
        .kernel_width = 65536,
        .ifm_zero_point = 0,
        .ofm_zero_point = 0,
    };
    try std.testing.expectError(error.BadShape, conv.run(p_u16, &.{}, &.{}, &.{}, &.{}));

    const p_u32_kernel = conv.Params{
        .ifm = .{ .height = 1, .width = 1, .depth = max32 },
        .ofm = .{ .height = 1, .width = 1, .depth = max32 },
        .kernel_height = max32,
        .kernel_width = max32,
        .ifm_zero_point = 0,
        .ofm_zero_point = 0,
    };
    try std.testing.expectError(error.BadShape, conv.run(p_u32_kernel, &.{}, &.{}, &.{}, &.{}));

    const p_zero_huge_depth = conv.Params{
        .ifm = .{ .height = 0, .width = 0, .depth = max32 },
        .ofm = .{ .height = 0, .width = 0, .depth = max32 },
        .kernel_height = 0,
        .kernel_width = 0,
        .ifm_zero_point = 0,
        .ofm_zero_point = 0,
    };
    try std.testing.expectError(error.BadShape, conv.run(p_zero_huge_depth, &.{}, &.{}, &.{}, &.{}));
}
