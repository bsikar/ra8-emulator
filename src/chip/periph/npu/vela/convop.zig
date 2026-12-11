//! NPU_OP_CONV and NPU_OP_DEPTHWISE for int8 per-channel convolutions: the
//! registers a Vela program sets, turned into a call to the datapath in
//! conv.zig. Supports NHWC/NHCWB16 layouts, int8 or int32 OFM, 2x IFM
//! upscaling (nearest or zeros/transpose), and SHRAM LUT activations.
const std = @import("std");

const addr = @import("addr.zig");
const conv = @import("conv.zig");
const dma = @import("dma.zig");
const fm = @import("fm.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const order = @import("order.zig");
const pool = @import("pool.zig");
const quant = @import("quant.zig");
const regs = @import("regs.zig");
const round = @import("round.zig");
const weights = @import("weights.zig");

pub const Error = minmax.Error || error{ BadWeights, BadScales, OutOfMemory };

pub const Stats = struct {
    elements: u64 = 0,
    macs: u64 = 0,
};

/// The registers only the convolution reads, raw.
pub const State = struct {
    weight_region: u16 = 0,
    ofm_blk_depth_m1: u16 = 0,
};

pub const Outcome = enum { applied, not_modelled };

/// Apply one cmd0 register set to `state`.
pub fn apply(state: *State, code: u10, param: u16) Outcome {
    const slot: *u16 = switch (code) {
        0x117 => &state.ofm_blk_depth_m1,
        0x128 => &state.weight_region,
        else => return .not_modelled,
    };
    slot.* = param;
    return .applied;
}

/// Everything the operator reads, as the program left it.
pub const Inputs = struct {
    bases: regs.State,
    maps: fm.State,
    quant: quant.State,
    kernel: pool.State,
    conv: State,
};

const part_kernel_first: u16 = 1 << 2;
const unmodelled_kernel_bits: u16 = (1 << 3) | (1 << 4) | (1 << 5);
const global_scale: u16 = 1 << 8;

const Config = struct {
    ifm: addr.Format,
    ofm: addr.Format,
    rounding: round.Rounding,
    upscale: conv.Upscale,
};

fn supported(inputs: Inputs) Error!Config {
    const maps = inputs.maps;
    const q = inputs.quant;
    if (q.acc_format != 0) return error.OperatorNotModelled;
    if (inputs.kernel.stride & unmodelled_kernel_bits != 0) return error.OperatorNotModelled;
    if (maps.ofm.precision & global_scale != 0) return error.OperatorNotModelled;
    if (maps.ifm_upscale > 2) return error.OperatorNotModelled;
    const ifm = addr.ifmFormat(maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (ifm.size != 1 or !ifm.signed) return error.OperatorNotModelled;
    if (!ofm.signed or (ofm.size != 1 and ofm.size != 4)) return error.OperatorNotModelled;
    if (!lut.supported(q.activation, ofm)) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{
        .ifm = ifm,
        .ofm = ofm,
        .rounding = rounding,
        .upscale = @fromBackingInt(@intCast(@as(u2, @intCast(maps.ifm_upscale)))),
    };
}

fn params(inputs: Inputs, cfg: Config, depthwise: bool) conv.Params {
    const maps = inputs.maps;
    const k = inputs.kernel;
    const s = pool.step(k.stride);
    const ofm = maps.ofmShape();
    const kh = @as(u32, k.height_m1) + 1;
    const kw = @as(u32, k.width_m1) + 1;
    const pad = maps.ifm_pad;
    const virt_h = ((ofm.height - 1) * s.y + kh) -| (@as(u32, pad.top) + pad.bottom);
    const virt_w = ((ofm.width - 1) * s.x + kw) -| (@as(u32, pad.left) + pad.right);
    const phys_h = if (cfg.upscale != .none) (virt_h + 1) / 2 else virt_h;
    const phys_w = if (cfg.upscale != .none) (virt_w + 1) / 2 else virt_w;
    const f8 = addr.Format{ .signed = true, .size = 1, .layout = .nhwc };
    return .{
        .ifm = .{ .height = phys_h, .width = phys_w, .depth = @as(u32, maps.ifm.depth_m1) + 1 },
        .ofm = .{ .height = ofm.height, .width = ofm.width, .depth = ofm.depth },
        .kernel_height = kh,
        .kernel_width = kw,
        .stride_x = s.x,
        .stride_y = s.y,
        .pad_top = pad.top,
        .pad_left = pad.left,
        .ifm_zero_point = minmax.signExtend(maps.ifm.zero_point, f8),
        .ofm_zero_point = if (cfg.ofm.size == 4 and inputs.quant.activation == 0)
            0
        else
            minmax.signExtend(maps.ofm.zero_point, cfg.ofm),
        .rounding = cfg.rounding,
        .activation_min = minmax.signExtend(inputs.quant.activation_min, f8),
        .activation_max = minmax.signExtend(inputs.quant.activation_max, f8),
        .depthwise = depthwise,
        .upscale = cfg.upscale,
    };
}

fn readBlock(
    gpa: std.mem.Allocator,
    memory: anytype,
    regions: *const dma.Regions,
    region: u16,
    offset: u64,
    len: u64,
) Error![]u8 {
    if (len > std.math.maxInt(u32)) return error.AddressTooHigh;
    const at = try minmax.location(regions, region, offset, @intCast(len));
    const buffer = try gpa.alloc(u8, @intCast(len));
    errdefer gpa.free(buffer);
    var done: usize = 0;
    while (done < buffer.len) {
        const step = @min(buffer.len - done, dma.chunk);
        memory.read(at + @as(u32, @intCast(done)), buffer[done..][0..step]) catch return error.Refused;
        done += step;
    }
    return buffer;
}

fn loadWeights(
    gpa: std.mem.Allocator,
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    p: conv.Params,
) Error![]i16 {
    const raw = try readBlock(
        gpa,
        memory,
        regions,
        inputs.conv.weight_region,
        inputs.bases.weight_base,
        inputs.bases.weight_length,
    );
    defer gpa.free(raw);
    const decoded = weights.decode(gpa, raw) catch |why| return if (why == error.OutOfMemory)
        error.OutOfMemory
    else
        error.BadWeights;
    defer gpa.free(decoded);
    const ifm_depth: u32 = if (p.depthwise) 1 else p.ifm.depth;
    const layout = order.Layout{
        .ofm_depth = p.ofm.depth,
        .kernel_height = p.kernel_height,
        .kernel_width = p.kernel_width,
        .ifm_depth = ifm_depth,
        .ofm_block_depth = @as(u32, inputs.conv.ofm_blk_depth_m1) + 1,
        .traversal = if (p.depthwise)
            .depthwise
        else if (inputs.kernel.stride & part_kernel_first != 0)
            .part_kernel_first
        else
            .depth_first,
    };
    const ohwi = try gpa.alloc(i16, p.ofm.depth * p.kernel_height * p.kernel_width * ifm_depth);
    errdefer gpa.free(ohwi);
    order.unpack(layout, decoded, ohwi) catch return error.BadWeights;
    return ohwi;
}

fn gatherPixel(
    memory: anytype,
    regions: *const dma.Regions,
    tiles: regs.Tiles,
    map: fm.Map,
    stride: quant.Stride,
    depth: u32,
    f: addr.Format,
    y: u32,
    x: u32,
    out: []u8,
) Error!void {
    var c: u32 = 0;
    while (c < depth) {
        const span: u32 = if (f.layout == .nhwc) depth - c else @min(addr.brick, depth - c);
        const at = try minmax.location(regions, map.region, addr.address(tiles, map, stride, f, y, x, c), span);
        memory.read(at, out[c..][0..span]) catch return error.Refused;
        c += span;
    }
}

fn gatherIfm(
    memory: anytype,
    regions: *const dma.Regions,
    tiles: regs.Tiles,
    map: fm.Map,
    stride: quant.Stride,
    shape: conv.Shape,
    f: addr.Format,
    buffer: []i8,
) Error!void {
    const raw = std.mem.sliceAsBytes(buffer);
    var index: usize = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| {
        try gatherPixel(
            memory,
            regions,
            tiles,
            map,
            stride,
            shape.depth,
            f,
            @intCast(y),
            @intCast(x),
            raw[index..][0..shape.depth],
        );
        index += shape.depth;
    };
}

fn packSpan(src: []const i32, size: u32, dst: []u8) void {
    for (src, 0..) |v, k| {
        if (size == 1) {
            dst[k] = @truncate(@as(u32, @bitCast(v)));
        } else {
            std.mem.writeInt(i32, dst[k * 4 ..][0..4], v, .little);
        }
    }
}

fn scatterPixel(
    memory: anytype,
    regions: *const dma.Regions,
    tiles: regs.Tiles,
    map: fm.Map,
    stride: quant.Stride,
    depth: u32,
    f: addr.Format,
    y: u32,
    x: u32,
    src: []const i32,
) Error!void {
    var scratch: [256]u8 = undefined;
    const max_span: u32 = @intCast(scratch.len / f.size);
    var c: u32 = 0;
    while (c < depth) {
        const avail: u32 = if (f.layout == .nhwc) depth - c else @min(addr.brick, depth - c);
        const span: u32 = @min(avail, max_span);
        const byte_len: u32 = span * f.size;
        packSpan(src[c..][0..span], f.size, scratch[0..byte_len]);
        const at = try minmax.location(regions, map.region, addr.address(tiles, map, stride, f, y, x, c), byte_len);
        memory.write(at, scratch[0..byte_len]) catch return error.Refused;
        c += span;
    }
}

fn scatterOfm(
    memory: anytype,
    regions: *const dma.Regions,
    tiles: regs.Tiles,
    map: fm.Map,
    stride: quant.Stride,
    shape: conv.Shape,
    f: addr.Format,
    buffer: []const i32,
) Error!void {
    var index: usize = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| {
        try scatterPixel(
            memory,
            regions,
            tiles,
            map,
            stride,
            shape.depth,
            f,
            @intCast(y),
            @intCast(x),
            buffer[index..][0..shape.depth],
        );
        index += shape.depth;
    };
}

/// Run one NPU_OP_CONV (or NPU_OP_DEPTHWISE) with no LUT table.
pub fn run(
    gpa: std.mem.Allocator,
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    depthwise: bool,
) Error!u64 {
    const empty = lut.Table{};
    const stats = try runWithLut(gpa, memory, regions, inputs, depthwise, &empty);
    return stats.elements;
}

/// Run one NPU_OP_CONV (or NPU_OP_DEPTHWISE) with LUT support.
pub fn runWithLut(
    gpa: std.mem.Allocator,
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    depthwise: bool,
    table: *const lut.Table,
) Error!Stats {
    const cfg = try supported(inputs);
    const p = params(inputs, cfg, depthwise);
    const maps = inputs.maps;
    const ohwi = try loadWeights(gpa, memory, regions, inputs, p);
    defer gpa.free(ohwi);
    const records = try readBlock(
        gpa,
        memory,
        regions,
        inputs.quant.scale_region,
        inputs.bases.scale_base,
        inputs.bases.scale_length,
    );
    defer gpa.free(records);
    const ifm = try gpa.alloc(i8, p.ifm.len());
    defer gpa.free(ifm);
    const ofm = try gpa.alloc(i32, p.ofm.len());
    defer gpa.free(ofm);
    try gatherIfm(memory, regions, inputs.bases.ifm, maps.ifm, inputs.quant.ifm_stride, p.ifm, cfg.ifm, ifm);
    conv.runWithLut(p, ifm, ohwi, records, cfg.ofm, inputs.quant, table, ofm) catch |why| {
        return if (why == error.MissingRecord) error.BadScales else error.OperatorNotModelled;
    };
    try scatterOfm(memory, regions, inputs.bases.ofm, maps.ofm, inputs.quant.ofm_stride, p.ofm, cfg.ofm, ofm);
    const taps: u64 = @as(u64, p.kernel_height) * p.kernel_width * (if (depthwise) 1 else p.ifm.depth);
    return .{ .elements = ofm.len, .macs = @as(u64, ofm.len) * taps };
}
