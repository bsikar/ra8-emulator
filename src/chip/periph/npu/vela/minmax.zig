//! Elementwise MIN and MAX (NPU_OP_ELEMENTWISE modes 3 and 4) over two
//! input feature maps into the output, clamped to ACTIVATION_MIN/MAX, plus
//! shared element load/store/broadcast helpers for the Vela operators.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const fm = @import("fm.zig");
const lut = @import("lut.zig");
const quant = @import("quant.zig");
const regs = @import("regs.zig");

pub const mode_min: u16 = 3;
pub const mode_max: u16 = 4;

pub const Error = error{ OperatorNotModelled, RegionOutOfRange, AddressTooHigh, Refused };

/// Everything the operator reads, as the program left it.
pub const Inputs = struct {
    bases: regs.State,
    maps: fm.State,
    quant: quant.State,
};

const Formats = struct {
    ifm: addr.Format,
    ifm2: addr.Format,
    ofm: addr.Format,
};

fn formats(inputs: Inputs) Error!Formats {
    const ifm = addr.ifmFormat(inputs.maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ifm2 = addr.ifmFormat(inputs.maps.ifm2.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(inputs.maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (ifm.size > 2 or ifm.signed != ofm.signed or ifm.size != ofm.size) return error.OperatorNotModelled;
    if (ifm2.signed != ifm.signed or ifm2.size != ifm.size) return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ifm2 = ifm2, .ofm = ofm };
}

fn supported(inputs: Inputs) Error!Formats {
    const maps = inputs.maps;
    const fmts = try formats(inputs);
    if (!lut.supported(inputs.quant.activation, fmts.ofm)) return error.OperatorNotModelled;
    if (maps.ifm.zero_point != maps.ofm.zero_point or maps.ifm2.zero_point != maps.ofm.zero_point) {
        return error.OperatorNotModelled;
    }
    return fmts;
}

pub fn signExtend(raw: u16, f: addr.Format) i32 {
    if (!f.signed) return raw;
    return if (f.size == 1) @as(i8, @bitCast(@as(u8, @truncate(raw)))) else @as(i16, @bitCast(raw));
}

pub fn location(regions: *const dma.Regions, region: u16, offset: u64, size: u32) Error!u32 {
    if (region >= regions.len) return error.RegionOutOfRange;
    const at = regions[region] +% offset;
    if (at < offset or at + size > @as(u64, std.math.maxInt(u32)) + 1) return error.AddressTooHigh;
    return @intCast(at);
}

pub fn load(memory: anytype, at: u32, f: addr.Format) Error!i32 {
    var bytes: [4]u8 = .{ 0, 0, 0, 0 };
    memory.read(at, bytes[0..f.size]) catch return error.Refused;
    if (f.size == 4) return std.mem.readInt(i32, &bytes, .little);
    return signExtend(std.mem.readInt(u16, bytes[0..2], .little), f);
}

pub fn store(memory: anytype, at: u32, value: i32, f: addr.Format) Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(i32, &bytes, value, .little);
    memory.write(at, bytes[0..f.size]) catch return error.Refused;
}

pub const broadcast_h: u16 = 1 << 0;
pub const broadcast_w: u16 = 1 << 1;
pub const broadcast_c: u16 = 1 << 2;
pub const broadcast_reverse: u16 = 1 << 6;
pub const broadcast_scalar: u16 = 1 << 7;

fn pinned(flags: u16, bit: u16, coordinate: u32) u32 {
    return if (flags & bit != 0) 0 else coordinate;
}

/// The IFM2 operand at (y, x, c), after broadcasting.
pub fn second(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    f: addr.Format,
    y: u32,
    x: u32,
    c: u32,
) Error!i32 {
    const maps = inputs.maps;
    const flags = maps.ifm2_broadcast;
    if (flags & broadcast_scalar != 0) {
        return if (f.signed) @as(i16, @bitCast(maps.ifm2_scalar)) else maps.ifm2_scalar;
    }
    const at = addr.address(
        inputs.bases.ifm2,
        maps.ifm2,
        inputs.quant.ifm2_stride,
        f,
        pinned(flags, broadcast_h, y),
        pinned(flags, broadcast_w, x),
        pinned(flags, broadcast_c, c),
    );
    return load(memory, try location(regions, maps.ifm2.region, at, f.size), f);
}

/// One output element: MIN or MAX of the two inputs, then the clamp.
pub fn combine(mode: u16, a: i32, b: i32, low: i32, high: i32) i32 {
    const picked = if (mode == mode_min) @min(a, b) else @max(a, b);
    return @min(@max(picked, low), high);
}

fn stepElement(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    fmts: Formats,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
) Error!void {
    const maps = inputs.maps;
    const q = inputs.quant;
    const a_at = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, fmts.ifm, y, x, c);
    const o_at = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, fmts.ofm, y, x, c);
    const a = try load(memory, try location(regions, maps.ifm.region, a_at, fmts.ifm.size), fmts.ifm);
    const b = try second(memory, regions, inputs, fmts.ifm2, y, x, c);
    const picked = if (mode == mode_min) @min(a, b) else @max(a, b);
    const out = lut.finalize(picked, 0, fmts.ofm, q, table);
    try store(memory, try location(regions, maps.ofm.region, o_at, fmts.ofm.size), out, fmts.ofm);
}

/// Run one MIN or MAX over the whole OFM with no LUT table.
pub fn run(memory: anytype, regions: *const dma.Regions, mode: u16, inputs: Inputs) Error!u64 {
    const empty = lut.Table{};
    return runWithLut(memory, regions, mode, inputs, &empty);
}

/// Run one MIN or MAX over the whole OFM. Returns the elements written.
pub fn runWithLut(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    table: *const lut.Table,
) Error!u64 {
    if (mode != mode_min and mode != mode_max) return error.OperatorNotModelled;
    const fmts = try supported(inputs);
    const shape = inputs.maps.ofmShape();
    var written: u64 = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| {
        for (0..shape.depth) |c| {
            try stepElement(memory, regions, mode, inputs, fmts, table, @intCast(y), @intCast(x), @intCast(c));
            written += 1;
        }
    };
    return written;
}
