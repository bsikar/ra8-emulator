//! Elementwise bitwise/shift operations: CLZ (mode 7), SHR (mode 8) and
//! SHL (mode 9) over signed 32-bit operands (Ethos-U55 TRM cmd0 0x006).
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const round = @import("round.zig");

pub const mode_clz: u16 = 7;
pub const mode_shr: u16 = 8;
pub const mode_shl: u16 = 9;

pub const Error = minmax.Error;
pub const Inputs = minmax.Inputs;

const reverse_operands: u16 = 1 << 6;

const Config = struct {
    ifm: addr.Format,
    ifm2: addr.Format,
    ofm: addr.Format,
    rounding: round.Rounding,
};

fn supported(mode: u16, inputs: Inputs) Error!Config {
    const maps = inputs.maps;
    const ifm = addr.ifmFormat(maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (!ifm.signed or ifm.size != 4 or !ofm.signed) return error.OperatorNotModelled;
    if (mode == mode_shr) {
        if (ofm.size != 1 and ofm.size != 4) return error.OperatorNotModelled;
    } else if (ofm.size != 4) {
        return error.OperatorNotModelled;
    }
    const ifm2 = if (mode == mode_clz)
        ifm
    else
        (addr.ifmFormat(maps.ifm2.precision) orelse return error.OperatorNotModelled);
    if (mode != mode_clz and (!ifm2.signed or ifm2.size != 4)) return error.OperatorNotModelled;
    if (!lut.supported(inputs.quant.activation, ofm)) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ifm2 = ifm2, .ofm = ofm, .rounding = rounding };
}

/// Shift `a` left by `shift`, saturating to signed 32-bit range on overflow.
pub fn shiftLeft(a: i32, shift: i32) i32 {
    if (shift <= 0) return a;
    if (shift >= 32) {
        if (a > 0) return std.math.maxInt(i32);
        if (a < 0) return std.math.minInt(i32);
        return 0;
    }
    const wide = @as(i64, a) << @intCast(shift);
    return @intCast(std.math.clamp(wide, std.math.minInt(i32), std.math.maxInt(i32)));
}

fn evalOne(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    cfg: Config,
    ofm_zp: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
) Error!void {
    const maps = inputs.maps;
    const q = inputs.quant;
    const reversed = maps.ifm2_broadcast & reverse_operands != 0;
    const a_at = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, cfg.ifm, y, x, c);
    const a = try minmax.load(memory, try minmax.location(regions, maps.ifm.region, a_at, cfg.ifm.size), cfg.ifm);
    const raw: i128 = if (mode == mode_clz)
        @intCast(@clz(@as(u32, @bitCast(a))))
    else blk: {
        const b = try minmax.second(memory, regions, inputs, cfg.ifm2, y, x, c);
        const left = if (reversed) b else a;
        const right = if (reversed) a else b;
        break :blk if (mode == mode_shr) round.shiftRight(left, right, cfg.rounding) else shiftLeft(left, right);
    };
    const out = lut.finalize(raw, ofm_zp, cfg.ofm, q, table);
    const o_at = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, cfg.ofm, y, x, c);
    try minmax.store(memory, try minmax.location(regions, maps.ofm.region, o_at, cfg.ofm.size), out, cfg.ofm);
}

/// Run one CLZ, SHR or SHL over the whole OFM. Returns the elements written.
pub fn run(memory: anytype, regions: *const dma.Regions, mode: u16, inputs: Inputs, table: *const lut.Table) Error!u64 {
    if (mode != mode_clz and mode != mode_shr and mode != mode_shl) return error.OperatorNotModelled;
    const cfg = try supported(mode, inputs);
    const maps = inputs.maps;
    const q = inputs.quant;
    const ofm_zp: i32 = if (cfg.ofm.size == 4 and q.activation == 0)
        0
    else
        minmax.signExtend(maps.ofm.zero_point, cfg.ofm);
    const shape = maps.ofmShape();
    var written: u64 = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| {
        for (0..shape.depth) |c| {
            try evalOne(memory, regions, mode, inputs, cfg, ofm_zp, table, @intCast(y), @intCast(x), @intCast(c));
            written += 1;
        }
    };
    return written;
}
