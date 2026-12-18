//! The int8 convolution datapath: what NPU_OP_CONV and NPU_OP_DEPTHWISE
//! compute for one OFM, once weights are in OHWI order and per-channel
//! scale-and-bias records are in hand. Supports optional 2x IFM upscaling
//! (nearest or zero-insertion for transposed conv), int8/int32 outputs and
//! SHRAM LUT activations.
const std = @import("std");

const addr = @import("addr.zig");
const bias = @import("bias.zig");
const lut = @import("lut.zig");
const quant = @import("quant.zig");
const round = @import("round.zig");

const chip_root = @import("../../../root.zig");

pub const Error = error{ BadShape, MissingRecord };

pub const Upscale = enum(u2) {
    none = 0,
    nearest = 1,
    zeros = 2,
};

pub const Shape = struct {
    height: u32,
    width: u32,
    depth: u32,

    pub fn len(self: Shape) usize {
        return @as(usize, self.height) * self.width * self.depth;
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
};

/// Run an int8->int8 convolution with no LUT activation.
pub fn run(p: Params, ifm: []const i8, ohwi: []const i16, records: []const u8, ofm: []i8) Error!void {
    const taps = @as(usize, p.kernel_height) * p.kernel_width * (if (p.depthwise) 1 else p.ifm.depth);
    if (ifm.len != p.ifm.len() or ofm.len != p.ofm.len() or ohwi.len != taps * p.ofm.depth) return error.BadShape;
    if (p.stride_x == 0 or p.stride_y == 0 or p.activation_min > p.activation_max) return error.BadShape;
    if (p.depthwise and p.ifm.depth != p.ofm.depth) return error.BadShape;
    for (0..p.ofm.depth) |o| {
        const record = bias.at(records, o) orelse return error.MissingRecord;
        const weights = ohwi[o * taps ..][0..taps];
        for (0..p.ofm.height) |y| for (0..p.ofm.width) |x| {
            const acc = accumulate(p, ifm, weights, @intCast(y), @intCast(x), o) + record.bias;
            const scaled = round.apply(acc, record.scale, record.shift, p.rounding) + p.ofm_zero_point;
            const clamped = std.math.clamp(scaled, p.activation_min, p.activation_max);
            ofm[(y * p.ofm.width + x) * p.ofm.depth + o] = @intCast(std.math.clamp(clamped, -128, 127));
        };
    }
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
    const taps = @as(usize, p.kernel_height) * p.kernel_width * (if (p.depthwise) 1 else p.ifm.depth);
    if (ifm.len != p.ifm.len() or ofm.len != p.ofm.len() or ohwi.len != taps * p.ofm.depth) return error.BadShape;
    if (p.stride_x == 0 or p.stride_y == 0) return error.BadShape;
    if (ofm_f.size == 1 and p.activation_min > p.activation_max) return error.BadShape;
    if (p.depthwise and p.ifm.depth != p.ofm.depth) return error.BadShape;
    for (0..p.ofm.depth) |o| {
        const record = bias.at(records, o) orelse return error.MissingRecord;
        const weights = ohwi[o * taps ..][0..taps];
        for (0..p.ofm.height) |y| for (0..p.ofm.width) |x| {
            const acc = accumulate(p, ifm, weights, @intCast(y), @intCast(x), o) + record.bias;
            const scaled = round.apply(acc, record.scale, record.shift, p.rounding);
            ofm[(y * p.ofm.width + x) * p.ofm.depth + o] =
                lut.finalize(scaled, p.ofm_zero_point, ofm_f, q, table);
        };
    }
}

fn mapCoord(v: i64, upscale: Upscale, limit: u32) ?usize {
    if (v < 0) return null;
    const mapped: i64 = switch (upscale) {
        .none => v,
        .nearest => v >> 1,
        .zeros => if ((v & 1) != 0) return null else v >> 1,
    };
    if (mapped >= limit) return null;
    return @intCast(mapped);
}

fn tapSum(p: Params, ifm: []const i8, weights: []const i16, pixel: usize, k: usize, o: usize) i64 {
    const zp = p.ifm_zero_point;
    if (p.depthwise) {
        return (@as(i64, ifm[pixel + o]) - zp) * weights[k];
    }
    const ifm_d = p.ifm.depth;
    const w_row = weights[k * ifm_d ..][0..ifm_d];
    const i_row = ifm[pixel..][0..ifm_d];
    var sum: i64 = 0;
    for (0..ifm_d) |c| {
        sum += (@as(i64, i_row[c]) - zp) * w_row[c];
    }
    return sum;
}

/// Sum one output pixel's taps for OFM channel `o`'s weights.
fn accumulate(p: Params, ifm: []const i8, weights: []const i16, y: u32, x: u32, o: usize) i64 {
    var acc: i64 = 0;
    const base_y = @as(i64, y) * p.stride_y - p.pad_top;
    const base_x = @as(i64, x) * p.stride_x - p.pad_left;
    for (0..p.kernel_height) |ky| {
        const iy = mapCoord(base_y + @as(i64, @intCast(ky)), p.upscale, p.ifm.height) orelse continue;
        for (0..p.kernel_width) |kx| {
            const ix = mapCoord(base_x + @as(i64, @intCast(kx)), p.upscale, p.ifm.width) orelse continue;
            const pixel = (iy * p.ifm.width + ix) * p.ifm.depth;
            acc += tapSum(p, ifm, weights, pixel, ky * p.kernel_width + kx, o);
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
