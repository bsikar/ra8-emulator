//! NPU_OP_POOL in REDUCE_SUM mode (pooling_mode 2): sums IFM values across
//! channels for each output pixel (y, x), applies optional global OFM_SCALE
//! under the configured rounding mode, adds OFM_ZERO_POINT and finalizes
//! through clamping or LUT activation.
const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const pool = @import("pool.zig");
const round = @import("round.zig");

pub const mode_reduce_sum: u16 = 2;
pub const Error = minmax.Error;

const global_scale: u16 = 1 << 8;
const dilation_bits: u16 = (1 << 3) | (1 << 4);

const Config = struct {
    ifm: addr.Format,
    ofm: addr.Format,
    rounding: round.Rounding,
    scaled: bool,
};

fn checkGeometry(inputs: pool.Inputs) Error!void {
    const pad = inputs.maps.ifm_pad;
    if (pad.top != 0 or pad.left != 0 or pad.right != 0 or pad.bottom != 0) return error.OperatorNotModelled;
    if (inputs.maps.ifm_upscale != 0 or inputs.maps.ofm.depth_m1 != 0) return error.OperatorNotModelled;
    if (inputs.kernel.stride & dilation_bits != 0) return error.OperatorNotModelled;
    if (inputs.kernel.width_m1 != 0 or inputs.kernel.height_m1 != 0) return error.OperatorNotModelled;
}

fn supported(inputs: pool.Inputs) Error!Config {
    try checkGeometry(inputs);
    const maps = inputs.maps;
    const ifm = addr.ifmFormat(maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (!ifm.signed or !ofm.signed) return error.OperatorNotModelled;
    if ((ifm.size != 1 and ifm.size != 4) or (ofm.size != 1 and ofm.size != 4)) return error.OperatorNotModelled;
    if (!lut.supported(inputs.quant.activation, ofm)) return error.OperatorNotModelled;
    const scaled = maps.ofm.precision & global_scale != 0;
    if (scaled and inputs.quant.ofm_scale.shift > 63) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ofm = ofm, .rounding = rounding, .scaled = scaled };
}

fn reducePixel(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    cfg: Config,
    ifm_zp: i32,
    ofm_zp: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
) Error!void {
    const maps = inputs.maps;
    const q = inputs.quant;
    const ifm_depth: u32 = @as(u32, maps.ifm.depth_m1) + 1;
    var sum: i64 = 0;
    for (0..ifm_depth) |c| {
        const at = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, cfg.ifm, y, x, @intCast(c));
        const v = try minmax.load(memory, try minmax.location(regions, maps.ifm.region, at, cfg.ifm.size), cfg.ifm);
        sum += @as(i64, v) - ifm_zp;
    }
    const scaled: i128 = if (cfg.scaled)
        round.apply(sum, q.ofm_scale.scale, @intCast(q.ofm_scale.shift), cfg.rounding)
    else
        sum;
    const out = lut.finalize(scaled, ofm_zp, cfg.ofm, q, table);
    const o_at = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, cfg.ofm, y, x, 0);
    try minmax.store(memory, try minmax.location(regions, maps.ofm.region, o_at, cfg.ofm.size), out, cfg.ofm);
}

/// Run one REDUCE_SUM over the whole OFM. Returns the elements written.
pub fn run(memory: anytype, regions: *const dma.Regions, inputs: pool.Inputs, table: *const lut.Table) Error!u64 {
    const cfg = try supported(inputs);
    const maps = inputs.maps;
    const q = inputs.quant;
    const ifm_zp: i32 = if (cfg.ifm.size == 4) 0 else minmax.signExtend(maps.ifm.zero_point, cfg.ifm);
    const ofm_zp: i32 = if (cfg.ofm.size == 4 and q.activation == 0)
        0
    else
        minmax.signExtend(maps.ofm.zero_point, cfg.ofm);
    const shape = maps.ofmShape();
    var written: u64 = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| {
        try reducePixel(memory, regions, inputs, cfg, ifm_zp, ofm_zp, table, @intCast(y), @intCast(x));
        written += 1;
    };
    return written;
}
