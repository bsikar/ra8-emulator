//! NPU_OP_POOL in AVERAGE mode (pooling_mode 1) for int8, including mixed
//! NHWC/NHCWB16 layouts, requantization (different zero points), 2x nearest
//! IFM upscaling, and LUT activations.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const pool = @import("pool.zig");
const round = @import("round.zig");

pub const mode_average: u16 = 1;

pub const Error = minmax.Error;

const global_scale: u16 = 1 << 8;
const dilation_bits: u16 = (1 << 3) | (1 << 4);

pub const padded_kernel_max: u32 = 8;
pub const padded_pad_before_max: u16 = 3;
pub const padded_pad_after_max: u16 = 4;

const Formats = struct {
    ifm: addr.Format,
    ofm: addr.Format,
    rounding: round.Rounding,
};

fn padded(inputs: pool.Inputs) bool {
    const pad = inputs.maps.ifm_pad;
    return pad.top != 0 or pad.left != 0 or pad.right != 0 or pad.bottom != 0;
}

fn common(inputs: pool.Inputs) Error!Formats {
    const maps = inputs.maps;
    if (inputs.kernel.stride & dilation_bits != 0) return error.OperatorNotModelled;
    const s = pool.step(inputs.kernel.stride);
    if (s.x > pool.max_step or s.y > pool.max_step) return error.OperatorNotModelled;
    const ifm = addr.ifmFormat(maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (!ifm.signed or !ofm.signed or ifm.size != 1 or ofm.size != 1) return error.OperatorNotModelled;
    if (!lut.supported(inputs.quant.activation, ofm)) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ofm = ofm, .rounding = rounding };
}

fn supported(inputs: pool.Inputs) Error!Formats {
    const maps = inputs.maps;
    const fmts = try common(inputs);
    if (maps.ifm_upscale > 1) return error.OperatorNotModelled;
    if (maps.ofm.precision & global_scale == 0 or inputs.quant.ofm_scale.shift > 63) return error.OperatorNotModelled;
    return fmts;
}

fn supportedPadded(inputs: pool.Inputs) Error!Formats {
    const maps = inputs.maps;
    const pad = maps.ifm_pad;
    const k = inputs.kernel;
    const scale = inputs.quant.ofm_scale;
    const fmts = try common(inputs);
    if (maps.ifm_upscale != 0) return error.OperatorNotModelled;
    if (maps.ifm.zero_point != 0 or maps.ofm.zero_point != 0) return error.OperatorNotModelled;
    if (maps.ofm.precision & global_scale != 0 and (scale.scale != 1 or scale.shift != 0)) {
        return error.OperatorNotModelled;
    }
    if (@as(u32, k.height_m1) + 1 > padded_kernel_max or
        @as(u32, k.width_m1) + 1 > padded_kernel_max) return error.OperatorNotModelled;
    if (pad.top > padded_pad_before_max or pad.left > padded_pad_before_max) return error.OperatorNotModelled;
    if (pad.bottom > padded_pad_after_max or pad.right > padded_pad_after_max) return error.OperatorNotModelled;
    return fmts;
}

fn windowSum(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    f: addr.Format,
    zero_point: i32,
    y: u32,
    x: u32,
    c: u32,
) Error!i64 {
    const maps = inputs.maps;
    const k = inputs.kernel;
    const s = pool.step(k.stride);
    const nearest = maps.ifm_upscale == 1;
    var sum: i64 = 0;
    for (0..@as(u32, k.height_m1) + 1) |ky| for (0..@as(u32, k.width_m1) + 1) |kx| {
        const vy = y * s.y + @as(u32, @intCast(ky));
        const vx = x * s.x + @as(u32, @intCast(kx));
        const iy = if (nearest) vy / 2 else vy;
        const ix = if (nearest) vx / 2 else vx;
        const at = addr.address(inputs.bases.ifm, maps.ifm, inputs.quant.ifm_stride, f, iy, ix, c);
        sum += try minmax.load(memory, try minmax.location(regions, maps.ifm.region, at, 1), f) - zero_point;
    };
    return sum;
}

/// One output element from a window sum.
pub fn average(sum: i64, scale: u32, shift: u6, rounding: round.Rounding, zero_point: i32, low: i32, high: i32) i32 {
    const scaled = round.apply(sum, scale, shift, rounding) + zero_point;
    return @intCast(std.math.clamp(scaled, low, high));
}

const Taps = struct { sum: i64 = 0, count: u32 = 0 };

fn paddedWindow(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    f: addr.Format,
    y: u32,
    x: u32,
    c: u32,
) Error!Taps {
    const maps = inputs.maps;
    const k = inputs.kernel;
    const s = pool.step(k.stride);
    const extent = pool.ifmExtent(inputs);
    var taps = Taps{};
    for (0..@as(u32, k.height_m1) + 1) |ky| for (0..@as(u32, k.width_m1) + 1) |kx| {
        const iy = @as(i64, y * s.y) + @as(i64, @intCast(ky)) - maps.ifm_pad.top;
        const ix = @as(i64, x * s.x) + @as(i64, @intCast(kx)) - maps.ifm_pad.left;
        if (iy < 0 or ix < 0 or iy >= extent.y or ix >= extent.x) continue;
        const at = addr.address(inputs.bases.ifm, maps.ifm, inputs.quant.ifm_stride, f, @intCast(iy), @intCast(ix), c);
        taps.sum += try minmax.load(memory, try minmax.location(regions, maps.ifm.region, at, 1), f);
        taps.count += 1;
    };
    return taps;
}

/// TensorFlow Lite's int8 AveragePool rounding: the sum divided by the tap
/// count, a half rounded away from zero, clamped.
pub fn divide(sum: i64, count: u32, low: i32, high: i32) i32 {
    const n: i64 = count;
    const q = if (sum > 0) @divTrunc(sum + @divTrunc(n, 2), n) else -@divTrunc(-sum + @divTrunc(n, 2), n);
    return @intCast(std.math.clamp(q, low, high));
}

fn stepPadded(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    fmts: Formats,
    low: i32,
    high: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
) Error!void {
    const taps = try paddedWindow(memory, regions, inputs, fmts.ifm, y, x, c);
    if (taps.count == 0) return error.OperatorNotModelled;
    const div_q = divide(taps.sum, taps.count, low, high);
    const out = lut.finalize(div_q, 0, fmts.ofm, inputs.quant, table);
    const o_at = addr.address(inputs.bases.ofm, inputs.maps.ofm, inputs.quant.ofm_stride, fmts.ofm, y, x, c);
    try minmax.store(memory, try minmax.location(regions, inputs.maps.ofm.region, o_at, 1), out, fmts.ofm);
}

fn runPadded(memory: anytype, regions: *const dma.Regions, inputs: pool.Inputs, table: *const lut.Table) Error!u64 {
    const fmts = try supportedPadded(inputs);
    const q = inputs.quant;
    const low = @max(minmax.signExtend(q.activation_min, fmts.ofm), -128);
    const high = @min(minmax.signExtend(q.activation_max, fmts.ofm), 127);
    if (low > high) return error.OperatorNotModelled;
    const shape = inputs.maps.ofmShape();
    var written: u64 = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| {
        for (0..shape.depth) |c| {
            try stepPadded(memory, regions, inputs, fmts, low, high, table, @intCast(y), @intCast(x), @intCast(c));
            written += 1;
        }
    };
    return written;
}

/// Run one AVERAGE pool over the whole OFM with no LUT table.
pub fn run(memory: anytype, regions: *const dma.Regions, inputs: pool.Inputs) Error!u64 {
    const empty = lut.Table{};
    return runWithLut(memory, regions, inputs, &empty);
}

/// Run one AVERAGE pool over the whole OFM. Returns the elements written.
pub fn runWithLut(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    table: *const lut.Table,
) Error!u64 {
    if (padded(inputs)) return runPadded(memory, regions, inputs, table);
    const fmts = try supported(inputs);
    const maps = inputs.maps;
    const q = inputs.quant;
    const zp_in = minmax.signExtend(maps.ifm.zero_point, fmts.ifm);
    const zp_out = minmax.signExtend(maps.ofm.zero_point, fmts.ofm);
    const low = @max(minmax.signExtend(q.activation_min, fmts.ofm), -128);
    const high = @min(minmax.signExtend(q.activation_max, fmts.ofm), 127);
    if (low > high) return error.OperatorNotModelled;
    const shape = maps.ofmShape();
    var written: u64 = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| for (0..shape.depth) |c| {
        const yy: u32 = @intCast(y);
        const xx: u32 = @intCast(x);
        const cc: u32 = @intCast(c);
        const sum = try windowSum(memory, regions, inputs, fmts.ifm, zp_in, yy, xx, cc);
        const scaled = round.apply(sum, q.ofm_scale.scale, @intCast(q.ofm_scale.shift), fmts.rounding);
        const out = lut.finalize(scaled, zp_out, fmts.ofm, q, table);
        const o_at = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, fmts.ofm, yy, xx, cc);
        try minmax.store(memory, try minmax.location(regions, maps.ofm.region, o_at, 1), out, fmts.ofm);
        written += 1;
    };
    return written;
}
