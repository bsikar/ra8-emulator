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
const span = @import("span.zig");

const chip_root = @import("../../../root.zig");

pub const mode_average: u16 = 1;

pub const Error = minmax.Error;

const global_scale: u16 = 1 << 8;
const dilation_bits: u16 = (1 << 3) | (1 << 4);

const padded_kernel_max: u32 = 8;
const padded_pad_before_max: u16 = 3;
const padded_pad_after_max: u16 = 4;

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
fn average(sum: i64, scale: u32, shift: u6, rounding: round.Rounding, zero_point: i32, low: i32, high: i32) i32 {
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
    const extent = pool.ifmExtent(inputs);
    var written: u64 = 0;
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            const yy: u32 = @intCast(y);
            const xx: u32 = @intCast(x);
            written += try runPaddedPixel(memory, regions, inputs, fmts, extent, low, high, table, yy, xx, shape.depth);
        }
    }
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
    if (!pool.withinWorkCap(inputs)) return error.OperatorNotModelled;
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
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            const yy: u32 = @intCast(y);
            const xx: u32 = @intCast(x);
            written += try runUnpaddedPixel(memory, regions, inputs, fmts, zp_in, zp_out, table, yy, xx, shape.depth);
        }
    }
    return written;
}

fn runPaddedPixel(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    fmts: Formats,
    extent: pool.Step,
    low: i32,
    high: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
    depth: u32,
) Error!u64 {
    var c: u32 = 0;
    while (c < depth) {
        const n = span.poolChunkLen(c, depth, fmts.ifm, fmts.ofm);
        if (n > 1 and tryPaddedChunk(memory, regions, inputs, fmts, extent, low, high, table, y, x, c, n)) {
            c += n;
            continue;
        }
        for (0..n) |i| {
            try stepPadded(memory, regions, inputs, fmts, low, high, table, y, x, c + @as(u32, @intCast(i)));
        }
        c += n;
    }
    return depth;
}

fn tryPaddedChunk(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    fmts: Formats,
    extent: pool.Step,
    low: i32,
    high: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
    n: u32,
) bool {
    const o_off = addr.address(inputs.bases.ofm, inputs.maps.ofm, inputs.quant.ofm_stride, fmts.ofm, y, x, c);
    const o_at = minmax.location(regions, inputs.maps.ofm.region, o_off, n) catch return false;
    const st = pool.step(inputs.kernel.stride);
    var sums: [span.tile_elems]i64 = @splat(0);
    const count = span.sumPaddedI8Window(
        memory,
        regions,
        inputs,
        fmts.ifm,
        extent.y,
        extent.x,
        st.y,
        st.x,
        y,
        x,
        c,
        n,
        o_at,
        &sums,
    ) orelse return false;
    if (count == 0) return false;
    var out_buf: [span.tile_elems]u8 = undefined;
    for (0..n) |i| {
        const out = lut.finalize(divide(sums[i], count, low, high), 0, fmts.ofm, inputs.quant, table);
        out_buf[i] = @truncate(@as(u32, @bitCast(out)));
    }
    return span.tryWriteChunk(memory, o_at, out_buf[0..n]);
}

fn runUnpaddedPixel(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    fmts: Formats,
    zp_in: i32,
    zp_out: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
    depth: u32,
) Error!u64 {
    const q = inputs.quant;
    const maps = inputs.maps;
    var c: u32 = 0;
    while (c < depth) {
        const n = span.poolChunkLen(c, depth, fmts.ifm, fmts.ofm);
        if (n > 1 and tryUnpaddedChunk(memory, regions, inputs, fmts, zp_in, zp_out, table, y, x, c, n)) {
            c += n;
            continue;
        }
        for (0..n) |i| {
            const cc = c + @as(u32, @intCast(i));
            const sum = try windowSum(memory, regions, inputs, fmts.ifm, zp_in, y, x, cc);
            const scaled = round.apply(sum, q.ofm_scale.scale, @intCast(q.ofm_scale.shift), fmts.rounding);
            const out = lut.finalize(scaled, zp_out, fmts.ofm, q, table);
            const o_off = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, fmts.ofm, y, x, cc);
            try minmax.store(memory, try minmax.location(regions, maps.ofm.region, o_off, 1), out, fmts.ofm);
        }
        c += n;
    }
    return depth;
}

fn tryUnpaddedChunk(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    fmts: Formats,
    zp_in: i32,
    zp_out: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
    n: u32,
) bool {
    const q = inputs.quant;
    const o_off = addr.address(inputs.bases.ofm, inputs.maps.ofm, q.ofm_stride, fmts.ofm, y, x, c);
    const o_at = minmax.location(regions, inputs.maps.ofm.region, o_off, n) catch return false;
    const kh = @as(u32, inputs.kernel.height_m1) + 1;
    const kw = @as(u32, inputs.kernel.width_m1) + 1;
    const st = pool.step(inputs.kernel.stride);
    const kernel_taps: u64 = @as(u64, kh) * @as(u64, kw);
    var sums: [span.tile_elems]i64 = @splat(-@as(i64, zp_in) * @as(i64, @intCast(kernel_taps)));
    if (!span.sumUnpaddedI8Window(memory, regions, inputs, fmts.ifm, kh, kw, st.y, st.x, y, x, c, n, o_at, &sums)) {
        return false;
    }
    var out_buf: [span.tile_elems]u8 = undefined;
    const shift: u6 = @intCast(q.ofm_scale.shift);
    for (0..n) |i| {
        const scaled = round.apply(sums[i], q.ofm_scale.scale, shift, fmts.rounding);
        const out = lut.finalize(scaled, zp_out, fmts.ofm, q, table);
        out_buf[i] = @truncate(@as(u32, @bitCast(out)));
    }
    return span.tryWriteChunk(memory, o_at, out_buf[0..n]);
}

const vela = chip_root.periph.npu.vela;

const avgpool = vela.avgpool;

const Memory = struct {
    bytes: [0x200]u8 = @splat(0),
    pub fn read(self: *@This(), at: u32, out: []u8) error{Refused}!void {
        if (at + out.len > self.bytes.len) return error.Refused;
        @memcpy(out, self.bytes[at..][0..out.len]);
    }
    pub fn write(self: *@This(), at: u32, data: []const u8) error{Refused}!void {
        if (at + data.len > self.bytes.len) return error.Refused;
        @memcpy(self.bytes[at..][0..data.len], data);
    }
};

fn hexBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| @panic(@errorName(err));
    return out;
}

test "a window sum divides by the kernel size, rounding half away from zero" {
    // Vela's quantise_pooling_scale(4) is 0x80000001 with shift 33.
    try std.testing.expectEqual(@as(i32, 3), avgpool.average(10, 0x8000_0001, 33, .double, 0, -128, 127));
    try std.testing.expectEqual(@as(i32, -3), avgpool.average(-10, 0x8000_0001, 33, .double, 0, -128, 127));
    try std.testing.expectEqual(@as(i32, 2), avgpool.average(9, 0x8000_0001, 33, .double, 0, -128, 127));
    try std.testing.expectEqual(@as(i32, 7), avgpool.average(10, 0x8000_0001, 33, .double, 4, -128, 127));
    try std.testing.expectEqual(@as(i32, 5), avgpool.average(100, 0x8000_0001, 33, .double, 0, -128, 5));
}

/// Real Vela 3.12.0 streams (ethos-u55-256) for TFLite AVERAGE_POOL_2D,
/// int8, VALID padding, scale 0.05 zero point -3 (Vela writes both zero
/// points as 0), IFM at region 1 offset 0. The words after the 32-byte
/// driver header, as Vela emitted them. 4x4x8 by 2x2 at stride 2 into
/// 2x2x8 (OFM_SCALE 0x80000001, shift 33):
const vela_avg_2x2 = [_]u32{
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004006, 0x00000001, 0x00004005, 0x00000020, 0x00004004,
    0x00000008, 0x00000109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00000103, 0x00000102, 0x0001011F, 0x00004010, 0x00000080, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x0001011B,
    0x0001011C, 0x0001011A, 0x00010112, 0x00010111, 0x00070113, 0x00004016,
    0x00000001, 0x00004015, 0x00000010, 0x00004014, 0x00000008, 0x00000118,
    0x01010114, 0x00010121, 0x00010120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00010116, 0x00010115, 0x00070117, 0x000A010D, 0x001E012D,
    0x00000124, 0x00214024, 0x80000001, 0x0000012F, 0x00010005, 0xFFFF0000,
};

const ifm_2x2 = hexBytes("0067b8930cc5bf1fa36f4d9544214e46bc02f53f396112ff034b468e1f3aa945" ++
    "49916e9abfe3c4d35fc0d2577681bcae" ++
    "d8231ffa8300b02ed38e743b1c273166511f787d58ff0638a88b22c233ac460be3f2a2b1bef6b0a1f4f3d9744502d1f3" ++
    "01fb62bf7913c7a88a9962fd17a2fc2dfe1dc1f7d5b36de6ba71e22f5f4f2aa6");

/// TFLite Micro's output; tflite-runtime agrees on every byte.
const ofm_2x2 = hexBytes("130a11c621d2e3f9daff3401fe31e736e1cf58ff47d80406e41dc7130efe06c8");

/// 5x5x8 by 3x3 at stride 1 into 3x3x8 (OFM_SCALE 0xE38E38E5, shift 35).
const vela_avg_3x3 = [_]u32{
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0004010B, 0x0004010C, 0x0004010A,
    0x00070104, 0x00004006, 0x00000001, 0x00004005, 0x00000028, 0x00004004,
    0x00000008, 0x00000109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00000103, 0x00000102, 0x0001011F, 0x00004010, 0x000000D0, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x0002011B,
    0x0002011C, 0x0002011A, 0x00020112, 0x00020111, 0x00070113, 0x00004016,
    0x00000001, 0x00004015, 0x00000018, 0x00004014, 0x00000008, 0x00000118,
    0x01010114, 0x00020121, 0x00020120, 0x00000122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x000A010D, 0x001E012D,
    0x00000124, 0x00234024, 0xE38E38E5, 0x0000012F, 0x00010005, 0xFFFF0000,
};

const ifm_3x3 = hexBytes("0067b8930cc5bf1fa36f4d9544214e46bc02f53f396112ff034b468e1f3aa945" ++
    "49916e9abfe3c4d35fc0d2577681bcae" ++
    "d8231ffa8300b02ed38e743b1c273166511f787d58ff0638a88b22c233ac460be3f2a2b1bef6b0a1f4f3d9744502d1f3" ++
    "01fb62bf7913c7a88a9962fd17a2fc2dfe1dc1f7d5b36de6ba71e22f5f4f2aa67d7826dc94e02de0ce99243e3bc45bfe" ++
    "d96e091e0766f9b3a2ec492d9fd42a051996cd1ea2f4d5677fe5e106b71f5a3133d5171a36c88785736c0547d9d59f83" ++
    "ac0526f1ec14c8da");

const ofm_3x3 = hexBytes("eb0507fb1fffe4fde0023e082811f220eedd40f420f8050efdfb0c1515f6f4e4" ++
    "f5fb381f12fd0004d9e03a141aea2103" ++
    "13f7fa0c06fcf7e016051a170df1f4d7e8fe231007e6f5d0");

/// Padded AVERAGE pool from Vela 3.12.0 (ethos-u55-256): 1x5x5x8 int8, 3x3 kernel, stride 2, SAME: one pad on
/// every side, so the
/// corner windows hold 4 taps and the edge windows 6. Out 1x3x3x8.
/// Vela emits it with IFM_PAD 1/1/1/1, no OFM_SCALE and OFM_PRECISION
/// 0x0001 (global scale off); IFM at 0x000, OFM at 0x0D0.
const vela_avg_same_5x5 = [_]u32{
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0004010B, 0x0004010C, 0x0004010A,
    0x00070104, 0x00004006, 0x00000001, 0x00004005, 0x00000028, 0x00004004,
    0x00000008, 0x00000109, 0x00010105, 0x00000107, 0x00010100, 0x00010101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x000000D0, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x0002011B,
    0x0002011C, 0x0002011A, 0x00020112, 0x00020111, 0x00070113, 0x00004016,
    0x00000001, 0x00004015, 0x00000018, 0x00004014, 0x00000008, 0x00000118,
    0x00010114, 0x00020121, 0x00020120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x000A010D, 0x001E012D,
    0x00000124, 0x0000012F, 0x00010005, 0xFFFF0000,
};

const ifm_same_5x5 = hexBytes("0067b8930cc5bf1fa36f4d9544214e46bc02f53f396112ff034b468e1f3aa945" ++
    "49916e9abfe3c4d35fc0d2577681bcae" ++
    "d8231ffa8300b02ed38e743b1c273166511f787d58ff0638a88b22c233ac460be3f2a2b1bef6b0a1f4f3d9744502d1f3" ++
    "01fb62bf7913c7a88a9962fd17a2fc2dfe1dc1f7d5b36de6ba71e22f5f4f2aa67d7826dc94e02de0ce99243e3bc45bfe" ++
    "d96e091e0766f9b3a2ec492d9fd42a051996cd1ea2f4d5677fe5e106b71f5a3133d5171a36c88785736c0547d9d59f83" ++
    "ac0526f1ec14c8da");

/// TensorFlow Lite's reference: each window sum over in-bounds taps,
/// divided by their count, a half rounded away from zero. tflite-runtime
/// agrees on every byte.
const ofm_same_5x5 = hexBytes("f62efdde12dade10e51743031926fd3911e154da1af2ee170c1ee916fdf1e1d4" ++
    "f5fb381f12fd0004d5f42d1505df2402" ++
    "3419ed0cd3112208371c0d1beff600cce6331f21db09e2c5");

/// Padded AVERAGE pool from Vela 3.12.0 (ethos-u55-256): 1x4x4x8 int8, 3x3 kernel, stride 1, SAME: one pad on
/// every side.
/// Out 1x4x4x8.
/// Vela emits it with IFM_PAD 1/1/1/1, no OFM_SCALE and OFM_PRECISION
/// 0x0001 (global scale off); IFM at 0x000, OFM at 0x080.
const vela_avg_same_4x4 = [_]u32{
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004006, 0x00000001, 0x00004005, 0x00000020, 0x00004004,
    0x00000008, 0x00000109, 0x00010105, 0x00000107, 0x00010100, 0x00010101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x00000080, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x0003011B,
    0x0003011C, 0x0003011A, 0x00030112, 0x00030111, 0x00070113, 0x00004016,
    0x00000001, 0x00004015, 0x00000020, 0x00004014, 0x00000008, 0x00000118,
    0x00010114, 0x00020121, 0x00020120, 0x00000122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x000A010D, 0x001E012D,
    0x00000124, 0x0000012F, 0x00010005, 0xFFFF0000,
};

const ifm_same_4x4 = hexBytes("0067b8930cc5bf1fa36f4d9544214e46bc02f53f396112ff034b468e1f3aa945" ++
    "49916e9abfe3c4d35fc0d2577681bcae" ++
    "d8231ffa8300b02ed38e743b1c273166511f787d58ff0638a88b22c233ac460be3f2a2b1bef6b0a1f4f3d9744502d1f3" ++
    "01fb62bf7913c7a88a9962fd17a2fc2dfe1dc1f7d5b36de6ba71e22f5f4f2aa6");

/// TensorFlow Lite's reference: each window sum over in-bounds taps,
/// divided by their count, a half rounded away from zero. tflite-runtime
/// agrees on every byte.
const ofm_same_4x4 = hexBytes("130a11c621d2e3f9fa0d0fe30bf2e203e70828fd1e11f122daff3401fe31e736" ++
    "0bf825e42dd3f907f8fd11eb0fececff" ++
    "e1f50ffb1a01f00ce0fb0c07ff1fda1207c245fd38cbedeffddd20f30bd3eeecdee4011111e2fff5df06f315f906fff3" ++
    "e1cf58ff47d80406e6e220f01dd707f0cbeef00216e10fe4e41dc7130efe06c8");

fn runVela(words: []const u32, ifm: []const u8, ofm_at: usize, ofm: []const u8) !void {
    var memory = Memory{};
    @memcpy(memory.bytes[0..ifm.len], ifm);
    const regions: vela.dma.Regions = @splat(0);
    const result = try vela.run.run(&memory, &regions, words);
    try std.testing.expectEqual(@as(u64, ofm.len), result.elements);
    try std.testing.expectEqualSlices(u8, ofm, memory.bytes[ofm_at..][0..ofm.len]);
}

test "a Vela-compiled unpadded average pool writes TFLite Micro's output" {
    try runVela(&vela_avg_2x2, &ifm_2x2, 0x00000080, &ofm_2x2);
    try runVela(&vela_avg_3x3, &ifm_3x3, 0x000000D0, &ofm_3x3);
}

fn withWord(index: usize, word: u32) [vela_avg_2x2.len]u32 {
    var words = vela_avg_2x2;
    words[index] = word;
    return words;
}

test "a padded window divides by its in-bounds taps, rounding half away from zero" {
    try std.testing.expectEqual(@as(i32, 3), avgpool.divide(10, 4, -128, 127));
    try std.testing.expectEqual(@as(i32, -3), avgpool.divide(-10, 4, -128, 127));
    try std.testing.expectEqual(@as(i32, 2), avgpool.divide(11, 6, -128, 127));
    try std.testing.expectEqual(@as(i32, -5), avgpool.divide(-9, 2, -128, 127));
}

test "a Vela-compiled SAME average pool writes TFLite's output" {
    try runVela(&vela_avg_same_5x5, &ifm_same_5x5, 0x000000D0, &ofm_same_5x5);
    try runVela(&vela_avg_same_4x4, &ifm_same_4x4, 0x00000080, &ofm_same_4x4);
}

test "a padded average pool outside Vela's form or the TRM limits is not modelled" {
    var memory = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    var words = vela_avg_same_4x4;
    const prec = std.mem.indexOfScalar(u32, &words, 0x00010114).?; // OFM_PRECISION, global scale off
    words[prec] = 0x01010114;
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &regions, &words));
    words = vela_avg_same_4x4;
    const top = std.mem.indexOfScalar(u32, &words, 0x00010100).?; // IFM_PAD_TOP 1
    words[top] = 0x00040100;
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &regions, &words));
    words = vela_avg_same_4x4;
    const zp = std.mem.indexOfScalar(u32, &words, 0x00000109).?; // IFM_ZERO_POINT 0
    words[zp] = 0x00050109;
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &regions, &words));
}

test "padded-with-scale, per-channel or activated average pools are not modelled" {
    var memory = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    const index = std.mem.indexOfScalar(u32, &vela_avg_2x2, 0x00000100).?; // IFM_PAD_TOP 0
    var words = withWord(index, 0x00010100);
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &regions, &words));
    words = withWord(std.mem.indexOfScalar(u32, &vela_avg_2x2, 0x01010114).?, 0x00010114);
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &regions, &words));
    words = withWord(std.mem.indexOfScalar(u32, &vela_avg_2x2, 0x00000125).?, 0x00030125);
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &regions, &words));
}

test "average pool rejects max kernel and huge shapes without u32 overflow or hang" {
    const RefusingMem = struct {
        pub fn read(_: *@This(), _: u32, _: []u8) error{Refused}!void {
            return error.Refused;
        }
        pub fn write(_: *@This(), _: u32, _: []const u8) error{Refused}!void {
            return error.Refused;
        }
    };
    var mem = RefusingMem{};
    const regions: vela.dma.Regions = @splat(0);
    var inputs = vela.pool.Inputs{
        .bases = .{ .ifm = .{ 0, 0, 0, 0 }, .ofm = .{ 0x100, 0, 0, 0 } },
        .maps = .{
            .ifm = .{ .width0_m1 = 0, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 3, .precision = 0x01, .zero_point = 0xFF80 },
            .ofm = .{ .width0_m1 = 0, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 3, .precision = 0x0101 },
            .ofm_width_m1 = 0,
            .ofm_height_m1 = 0,
        },
        .quant = .{
            .activation_min = 0xFF80,
            .activation_max = 0x007F,
            .ofm_scale = .{ .scale = 1, .shift = 0 },
            .ifm_stride = .{ .x = 4, .y = 4, .c = 1 },
            .ofm_stride = .{ .x = 4, .y = 4, .c = 1 },
        },
        .kernel = .{ .width_m1 = 0xFFFF, .height_m1 = 0xFFFF, .stride = 0 },
    };
    // Direct unpadded chunk setup with 65536*65536 taps must not overflow u32.
    const fmts = try supported(inputs);
    const empty = vela.lut.Table{};
    try std.testing.expect(!tryUnpaddedChunk(&mem, &regions, inputs, fmts, -128, 0, &empty, 0, 0, 0, 4));
    // Public entrypoint rejects over-cap tap counts in O(1).
    try std.testing.expectError(error.OperatorNotModelled, avgpool.run(&mem, &regions, inputs));
    // Huge OFM shape on padded path is also rejected by the work cap.
    inputs.kernel = .{ .width_m1 = 1, .height_m1 = 1, .stride = 0 };
    inputs.maps.ifm_pad.top = 1;
    inputs.maps.ofm_height_m1 = 0xFFFF;
    inputs.maps.ofm_width_m1 = 0xFFFF;
    try std.testing.expectError(error.OperatorNotModelled, avgpool.run(&mem, &regions, inputs));
}
