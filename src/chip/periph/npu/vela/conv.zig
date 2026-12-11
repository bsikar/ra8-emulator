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
