//! Elementwise ADD and SUB (NPU_OP_ELEMENTWISE modes 1 and 2, Ethos-U55
//! TRM 102420_0200_02 cmd0 0x006) for signed int8 and int32 tensors.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const round = @import("round.zig");

pub const mode_add: u16 = 1;
pub const mode_sub: u16 = 2;

pub const Error = minmax.Error;
pub const Inputs = minmax.Inputs;

const global_scale: u16 = 1 << 8;

/// How each operand is brought to the common scale before the add.
pub const Operands = union(enum) {
    simplified: struct { a: u32, b: u32 },
    advanced: struct { scale_a: bool, scale: u32, shift: u6 },

    pub fn decode(ifm_precision: u16, opa: anytype, opb: anytype) ?Operands {
        return switch ((ifm_precision >> 8) & 3) {
            0 => if (opa.shift != 0 or opb.shift != 0) null else .{ .simplified = .{ .a = opa.scale, .b = opb.scale } },
            1, 2 => |which| if (opa.shift < 11 or opa.shift > 43) null else .{ .advanced = .{
                .scale_a = which == 1,
                .scale = opa.scale,
                .shift = @intCast(opa.shift + 20),
            } },
            else => null,
        };
    }

    fn scaled(self: Operands, value: i32, is_a: bool) i64 {
        return switch (self) {
            .simplified => |s| @as(i64, value) * (if (is_a) s.a else s.b),
            .advanced => |s| if (s.scale_a == is_a)
                @intCast(round.apply(@as(i64, value) << 20, s.scale, s.shift, .double))
            else
                @as(i64, value) << 19,
        };
    }
};

const Config = struct {
    ifm: addr.Format,
    ifm2: addr.Format,
    ofm: addr.Format,
    rounding: round.Rounding,
};

const ZeroPoints = struct { a: i32, b: i32, o: i32 };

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
pub fn element(
    mode: u16,
    operands: Operands,
    a: i32,
    b: i32,
    scale: u32,
    shift: u6,
    rounding: round.Rounding,
    ofm_zero_point: i32,
    low: i32,
    high: i32,
) i32 {
    const left = operands.scaled(a, true);
    const right = operands.scaled(b, false);
    const raw = if (mode == mode_sub) left - right else left + right;
    const out = round.apply(raw, scale, shift, rounding) + ofm_zero_point;
    return @intCast(std.math.clamp(out, low, high));
}

fn stepElement(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    cfg: Config,
    operands: Operands,
    zp: ZeroPoints,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
) Error!void {
    const maps = inputs.maps;
    const q = inputs.quant;
    const reversed = maps.ifm2_broadcast & minmax.broadcast_reverse != 0;
    const a_at = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, cfg.ifm, y, x, c);
    const o_at = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, cfg.ofm, y, x, c);
    const a = try minmax.load(memory, try minmax.location(regions, maps.ifm.region, a_at, cfg.ifm.size), cfg.ifm);
    const b = try minmax.second(memory, regions, inputs, cfg.ifm2, y, x, c);
    const left = operands.scaled(a - zp.a, true);
    const right = operands.scaled(b - zp.b, false);
    const raw = if (mode == mode_sub) (if (reversed) right - left else left - right) else left + right;
    const scaled = round.apply(raw, q.ofm_scale.scale, @intCast(q.ofm_scale.shift), cfg.rounding);
    const out = lut.finalize(scaled, zp.o, cfg.ofm, q, table);
    try minmax.store(memory, try minmax.location(regions, maps.ofm.region, o_at, cfg.ofm.size), out, cfg.ofm);
}

/// Run one ADD or SUB over the whole OFM with no LUT table.
pub fn run(memory: anytype, regions: *const dma.Regions, mode: u16, inputs: Inputs) Error!u64 {
    const empty = lut.Table{};
    return runWithLut(memory, regions, mode, inputs, &empty);
}

/// Run one ADD or SUB over the whole OFM. Returns the elements written.
pub fn runWithLut(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    table: *const lut.Table,
) Error!u64 {
    if (mode != mode_add and mode != mode_sub) return error.OperatorNotModelled;
    const cfg = try supported(inputs);
    const maps = inputs.maps;
    const q = inputs.quant;
    const operands = Operands.decode(maps.ifm.precision, q.opa_scale, q.opb_scale) orelse
        return error.OperatorNotModelled;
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
            try stepElement(
                memory,
                regions,
                mode,
                inputs,
                cfg,
                operands,
                zp,
                table,
                @intCast(y),
                @intCast(x),
                @intCast(c),
            );
            written += 1;
        }
    };
    return written;
}
