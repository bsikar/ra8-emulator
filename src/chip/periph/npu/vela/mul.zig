//! Elementwise MUL (NPU_OP_ELEMENTWISE mode 0, Ethos-U55 TRM
//! 102420_0200_02 cmd0 0x006) for signed int8 and int32 tensors.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const round = @import("round.zig");

pub const mode_mul: u16 = 0;

pub const Error = minmax.Error;
pub const Inputs = minmax.Inputs;

const global_scale: u16 = 1 << 8;

const Config = struct {
    ifm: addr.Format,
    ifm2: addr.Format,
    ofm: addr.Format,
    rounding: round.Rounding,
};

fn signed8or32(f: ?addr.Format) ?addr.Format {
    const v = f orelse return null;
    if (!v.signed or (v.size != 1 and v.size != 4)) return null;
    return v;
}

fn supported(inputs: Inputs) Error!Config {
    const maps = inputs.maps;
    const q = inputs.quant;
    if (maps.ofm.precision & global_scale == 0 or q.ofm_scale.shift > 63) return error.OperatorNotModelled;
    const ifm = signed8or32(addr.ifmFormat(maps.ifm.precision)) orelse return error.OperatorNotModelled;
    const ifm2 = signed8or32(addr.ifmFormat(maps.ifm2.precision)) orelse return error.OperatorNotModelled;
    const ofm = signed8or32(addr.ofmFormat(maps.ofm.precision)) orelse return error.OperatorNotModelled;
    if (ifm.size != ifm2.size) return error.OperatorNotModelled;
    if (!lut.supported(q.activation, ofm)) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ifm2 = ifm2, .ofm = ofm, .rounding = rounding };
}

/// One output element from the two zero-point-adjusted operands.
pub fn product(
    a: i32,
    b: i32,
    scale: u32,
    shift: u6,
    rounding: round.Rounding,
    ofm_zero_point: i32,
    low: i32,
    high: i32,
) i32 {
    const scaled = round.apply(@as(i64, a) * b, scale, shift, rounding) + ofm_zero_point;
    return @intCast(std.math.clamp(scaled, low, high));
}

const ZeroPoints = struct { a: i32, b: i32, o: i32 };

fn stepElement(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    cfg: Config,
    zp: ZeroPoints,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
) Error!void {
    const maps = inputs.maps;
    const q = inputs.quant;
    const shift: u6 = @intCast(q.ofm_scale.shift);
    const a_at = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, cfg.ifm, y, x, c);
    const o_at = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, cfg.ofm, y, x, c);
    const a = try minmax.load(memory, try minmax.location(regions, maps.ifm.region, a_at, cfg.ifm.size), cfg.ifm);
    const b = try minmax.second(memory, regions, inputs, cfg.ifm2, y, x, c);
    const scaled: i128 = if (cfg.ifm.size == 4)
        (if (shift == 0) @as(i128, a) * b else round.applySigned(a, b, shift, cfg.rounding))
    else
        round.apply(@as(i64, a - zp.a) * (b - zp.b), q.ofm_scale.scale, shift, cfg.rounding);
    const out = lut.finalize(scaled, zp.o, cfg.ofm, q, table);
    try minmax.store(memory, try minmax.location(regions, maps.ofm.region, o_at, cfg.ofm.size), out, cfg.ofm);
}

/// Run one MUL over the whole OFM with no LUT table.
pub fn run(memory: anytype, regions: *const dma.Regions, inputs: Inputs) Error!u64 {
    const empty = lut.Table{};
    return runWithLut(memory, regions, inputs, &empty);
}

/// Run one MUL over the whole OFM. Returns the elements written.
pub fn runWithLut(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    table: *const lut.Table,
) Error!u64 {
    const cfg = try supported(inputs);
    const maps = inputs.maps;
    const q = inputs.quant;
    const zp = ZeroPoints{
        .a = if (cfg.ifm.size == 4) 0 else minmax.signExtend(maps.ifm.zero_point, cfg.ifm),
        .b = if (cfg.ifm2.size == 4) 0 else minmax.signExtend(maps.ifm2.zero_point, cfg.ifm2),
        .o = if (cfg.ofm.size == 4 and q.activation == 0) 0 else minmax.signExtend(maps.ofm.zero_point, cfg.ofm),
    };
    if (cfg.ofm.size == 1) {
        const low = @max(minmax.signExtend(q.activation_min, cfg.ofm), -128);
        const high = @min(minmax.signExtend(q.activation_max, cfg.ofm), 127);
        if (low > high) return error.OperatorNotModelled;
    }
    const shape = maps.ofmShape();
    var written: u64 = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| {
        for (0..shape.depth) |c| {
            try stepElement(memory, regions, inputs, cfg, zp, table, @intCast(y), @intCast(x), @intCast(c));
            written += 1;
        }
    };
    return written;
}
