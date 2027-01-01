//! NPU_OP_CONV and NPU_OP_DEPTHWISE for int8 per-channel convolutions: the
//! registers a Vela program sets, turned into a call to the datapath in
//! conv.zig. Supports NHWC/NHCWB16 layouts, int8 or int32 OFM, 2x IFM
//! upscaling (nearest or zeros/transpose), and SHRAM LUT activations.
const std = @import("std");

const addr = @import("addr.zig");
const bias = @import("bias.zig");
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

const chip_root = @import("../../../root.zig");

pub const Error = minmax.Error || error{ BadWeights, BadScales, OutOfMemory };

/// Ceiling on weight/scale guest DMA blocks read into host memory (32 MiB).
pub const max_block_bytes: u64 = 32 * 1024 * 1024;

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
    global_scale: ?bias.Record = null,
};

fn decodeGlobalScale(maps: fm.State, q: quant.State) Error!?bias.Record {
    if (maps.ofm.precision & global_scale == 0) return null;
    if (q.ofm_scale.shift > 63) return error.OperatorNotModelled;
    return .{ .bias = 0, .scale = q.ofm_scale.scale, .shift = @intCast(q.ofm_scale.shift) };
}

fn supported(inputs: Inputs) Error!Config {
    const maps = inputs.maps;
    const q = inputs.quant;
    if (q.acc_format > 1) return error.OperatorNotModelled;
    if (inputs.kernel.stride & unmodelled_kernel_bits != 0) return error.OperatorNotModelled;
    if (maps.ifm_upscale > 2) return error.OperatorNotModelled;
    const gs = try decodeGlobalScale(maps, q);
    const ifm = addr.ifmFormat(maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (ifm.size != 1 or !ifm.signed) return error.OperatorNotModelled;
    if (!ofm.signed or (ofm.size != 1 and ofm.size != 4)) return error.OperatorNotModelled;
    if (!lut.supported(q.activation, ofm) or !lut.validBounds(q, ofm)) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{
        .ifm = ifm,
        .ofm = ofm,
        .rounding = rounding,
        .upscale = @fromBackingInt(@intCast(@as(u2, @intCast(maps.ifm_upscale)))),
        .global_scale = gs,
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
        .global_scale = cfg.global_scale,
        .acc_format = inputs.quant.acc_format,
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
    if (len > max_block_bytes) return error.AddressTooHigh;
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
    const vol = layout.checkedVolume() orelse return error.BadWeights;
    const expected = order.paddedLength(layout) catch return error.BadWeights;
    const raw = try readBlock(
        gpa,
        memory,
        regions,
        inputs.conv.weight_region,
        inputs.bases.weight_base,
        inputs.bases.weight_length,
    );
    defer gpa.free(raw);
    const decoded = weights.decodeBounded(gpa, raw, expected) catch |why|
        return if (why == error.OutOfMemory) error.OutOfMemory else error.BadWeights;
    defer gpa.free(decoded);
    const ohwi = try gpa.alloc(i16, vol);
    errdefer gpa.free(ohwi);
    order.unpack(layout, decoded, ohwi) catch return error.BadWeights;
    return ohwi;
}

const bulk_chunk: usize = 4096;

const Io = struct {
    regions: *const dma.Regions,
    tiles: regs.Tiles,
    map: fm.Map,
    stride: quant.Stride,
    f: addr.Format,

    fn isSingleTileNhwc(self: Io, shape: conv.Shape) bool {
        if (self.f.layout != .nhwc or shape.width == 0 or shape.height == 0) return false;
        if (shape.width - 1 > self.map.width0_m1 or shape.height - 1 > self.map.height0_m1) return false;
        const len = shape.checkedLen() orelse return false;
        if (@as(u64, len) * self.f.size > std.math.maxInt(u32)) return false;
        return self.stride.x == @as(u64, shape.depth) * self.f.size;
    }

    fn rowLocation(self: Io, y: usize, len: usize) Error!u32 {
        const row_off = std.math.mul(u64, y, self.stride.y) catch return error.AddressTooHigh;
        const off = std.math.add(u64, self.tiles[0], row_off) catch return error.AddressTooHigh;
        return minmax.location(self.regions, self.map.region, off, @intCast(len));
    }
};

fn gatherPixel(memory: anytype, io: Io, depth: u32, y: u32, x: u32, out: []u8) Error!void {
    var c: u32 = 0;
    while (c < depth) {
        const span: u32 = if (io.f.layout == .nhwc) depth - c else @min(addr.brick, depth - c);
        const off = addr.address(io.tiles, io.map, io.stride, io.f, y, x, c);
        const at = try minmax.location(io.regions, io.map.region, off, span);
        memory.read(at, out[c..][0..span]) catch return error.Refused;
        c += span;
    }
}

fn readChunked(memory: anytype, at: u32, out: []u8) Error!void {
    var done: usize = 0;
    while (done < out.len) {
        const step = @min(out.len - done, bulk_chunk);
        memory.read(at + @as(u32, @intCast(done)), out[done..][0..step]) catch return error.Refused;
        done += step;
    }
}

fn gatherIfm(memory: anytype, io: Io, shape: conv.Shape, buffer: []i8) Error!void {
    const raw = std.mem.sliceAsBytes(buffer);
    if (io.isSingleTileNhwc(shape)) {
        const row_bytes = @as(usize, shape.width) * shape.depth;
        if (io.stride.y == row_bytes) {
            const at = try minmax.location(io.regions, io.map.region, io.tiles[0], @intCast(raw.len));
            try readChunked(memory, at, raw);
            return;
        }
        for (0..shape.height) |y| {
            try readChunked(memory, try io.rowLocation(y, row_bytes), raw[y * row_bytes ..][0..row_bytes]);
        }
        return;
    }
    var index: usize = 0;
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            try gatherPixel(memory, io, shape.depth, @intCast(y), @intCast(x), raw[index..][0..shape.depth]);
            index += shape.depth;
        }
    }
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

fn writePackedChunked(memory: anytype, at: u32, src: []const i32, size: u32) Error!void {
    var scratch: [bulk_chunk]u8 = undefined;
    const max_el: usize = bulk_chunk / size;
    var done: usize = 0;
    while (done < src.len) {
        const n = @min(src.len - done, max_el);
        const bytes = n * size;
        packSpan(src[done..][0..n], size, scratch[0..bytes]);
        memory.write(at + @as(u32, @intCast(done * size)), scratch[0..bytes]) catch return error.Refused;
        done += n;
    }
}

fn scatterPixel(memory: anytype, io: Io, depth: u32, y: u32, x: u32, src: []const i32) Error!void {
    var scratch: [256]u8 = undefined;
    const max_span: u32 = @intCast(scratch.len / io.f.size);
    var c: u32 = 0;
    while (c < depth) {
        const avail: u32 = if (io.f.layout == .nhwc) depth - c else @min(addr.brick, depth - c);
        const span: u32 = @min(avail, max_span);
        const byte_len: u32 = span * io.f.size;
        packSpan(src[c..][0..span], io.f.size, scratch[0..byte_len]);
        const off = addr.address(io.tiles, io.map, io.stride, io.f, y, x, c);
        const at = try minmax.location(io.regions, io.map.region, off, byte_len);
        memory.write(at, scratch[0..byte_len]) catch return error.Refused;
        c += span;
    }
}

fn scatterOfm(memory: anytype, io: Io, shape: conv.Shape, buffer: []const i32) Error!void {
    if (io.isSingleTileNhwc(shape)) {
        const row_elems = @as(usize, shape.width) * shape.depth;
        const row_bytes = row_elems * io.f.size;
        if (io.stride.y == row_bytes) {
            const at = try minmax.location(io.regions, io.map.region, io.tiles[0], @intCast(buffer.len * io.f.size));
            try writePackedChunked(memory, at, buffer, io.f.size);
            return;
        }
        for (0..shape.height) |y| {
            const at = try io.rowLocation(y, row_bytes);
            try writePackedChunked(memory, at, buffer[y * row_elems ..][0..row_elems], io.f.size);
        }
        return;
    }
    var index: usize = 0;
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            try scatterPixel(memory, io, shape.depth, @intCast(y), @intCast(x), buffer[index..][0..shape.depth]);
            index += shape.depth;
        }
    }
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
    const ifm_len = p.ifm.checkedLen() orelse return error.OperatorNotModelled;
    const ofm_len = p.ofm.checkedLen() orelse return error.OperatorNotModelled;
    if (ifm_len > conv.max_elements or ofm_len > conv.max_elements) return error.OperatorNotModelled;
    const maps = inputs.maps;
    const ohwi = try loadWeights(gpa, memory, regions, inputs, p);
    defer gpa.free(ohwi);
    const load_scales = cfg.global_scale == null or inputs.bases.scale_length > 0;
    const records = if (load_scales) try readBlock(
        gpa,
        memory,
        regions,
        inputs.quant.scale_region,
        inputs.bases.scale_base,
        inputs.bases.scale_length,
    ) else &[_]u8{};
    defer if (load_scales) gpa.free(records);
    const ifm = try gpa.alloc(i8, ifm_len);
    defer gpa.free(ifm);
    const ofm = try gpa.alloc(i32, ofm_len);
    defer gpa.free(ofm);
    const ifm_io = Io{
        .regions = regions,
        .tiles = inputs.bases.ifm,
        .map = maps.ifm,
        .stride = inputs.quant.ifm_stride,
        .f = cfg.ifm,
    };
    const ofm_io = Io{
        .regions = regions,
        .tiles = inputs.bases.ofm,
        .map = maps.ofm,
        .stride = inputs.quant.ofm_stride,
        .f = cfg.ofm,
    };
    try gatherIfm(memory, ifm_io, p.ifm, ifm);
    conv.runWithLut(p, ifm, ohwi, records, cfg.ofm, inputs.quant, table, ofm) catch |why| {
        return if (why == error.MissingRecord) error.BadScales else error.OperatorNotModelled;
    };
    try scatterOfm(memory, ofm_io, p.ofm, ofm);
    const taps: u64 = @as(u64, p.kernel_height) * p.kernel_width * (if (depthwise) 1 else p.ifm.depth);
    return .{ .elements = ofm.len, .macs = @as(u64, ofm.len) * taps };
}

test "a Vela-compiled 3x3 stride-2 SAME conv writes TFLite Micro's output" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x40..][0..flash.len], &flash);
    @memcpy(memory.bytes[0x800..][0..test_ifm.len], &test_ifm);
    const result = try vela.run.run(&memory, &test_regions, &vela_conv3x3);
    try std.testing.expectEqual(@as(u64, 0x250), result.moved);
    try std.testing.expectEqual(@as(u64, 54), result.elements);
    try std.testing.expectEqualSlices(u8, &test_ofm, memory.bytes[0x920..][0..test_ofm.len]);
}

test "a conv with dilation set is not modelled" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x40..][0..flash.len], &flash);
    var words = vela_conv3x3;
    words[60] |= (1 << 3) << 16; // KERNEL_STRIDE parameter: x dilation 2
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &test_regions, &words));
}

test "a corrupt weight stream is refused as BadWeights" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x40..][0..flash.len], &flash);
    var words = vela_conv3x3;
    words[65] = 0x0000_0010; // WEIGHT_LENGTH payload 0x210 -> 0x10: the stream runs out
    try std.testing.expectError(error.BadWeights, vela.run.run(&memory, &test_regions, &words));
}

/// TFLite DEPTHWISE_CONV_2D, 3x3 kernel, stride 2, SAME padding, depth
/// multiplier 1, per-channel int8: 1x6x6x8 in (zero point -5) to 1x3x3x8
/// out (zero point 7). Vela pads one row at the bottom and one column at
/// the right, sets KERNEL_STRIDE 3 (both strides 2), DMAs flash 0x50 (0xD0
/// bytes) to region 1 offset 0x170, and runs NPU_OP_DEPTHWISE with the IFM
/// at region 1 offset 0x000 and the OFM at 0x120. The 336 bytes after the
/// 32-byte driver header, as Vela emitted them.
const vela_depthwise = [_]u32{
    0x00000130, 0x00004030, 0x00000050, 0x00010131, 0x00004031, 0x00000170,
    0x00004032, 0x000000D0, 0x00000010, 0x0001010F, 0x00004000, 0x00000000,
    0x00004001, 0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000,
    0x0005010B, 0x0005010C, 0x0005010A, 0x00070104, 0x00004006, 0x00000001,
    0x00004005, 0x00000030, 0x00004004, 0x00000008, 0xFFFB0109, 0x00010105,
    0x00000107, 0x00000100, 0x00000101, 0x00010103, 0x00010102, 0x0001011F,
    0x00004010, 0x00000120, 0x00004011, 0x00000000, 0x00004012, 0x00000000,
    0x00004013, 0x00000000, 0x0002011B, 0x0002011C, 0x0002011A, 0x00020112,
    0x00020111, 0x00070113, 0x00004016, 0x00000001, 0x00004015, 0x00000018,
    0x00004014, 0x00000008, 0x00070118, 0x00010114, 0x00020121, 0x00020120,
    0x00030122, 0x00010128, 0x00004020, 0x000001C0, 0x00004021, 0x00000080,
    0x00010129, 0x00004022, 0x00000170, 0x00004023, 0x00000050, 0x00000125,
    0xFF800126, 0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x000A010D,
    0x001E012D, 0x00000124, 0x0000012F, 0x00000011, 0x00000003, 0xFFFF0000,
};

/// The 0xD0 flash bytes from offset 0x50: 80 bytes of scale records, then
/// 128 bytes of weight stream.
const dw_flash = hexBytes("17faffffff6fcee9642644fbffffff2e57715226b3ffffffff5cb5235526aa05" ++
    "000000fb74dc632623fbffffff9990c0" ++
    "73273405000000719e475d269a030000006dde1f6a2668f9ffffffcfd28d5b28300254f4bdcefb27c584c3f2a0f02f1f" ++
    "ff8e2e0ecead9d5d1dfd8c7c6c9cfb7a5a3afae989b900f0e25dfa4ffebb0c1e0300ad00f56d3be2ceaa6b0dd98d11e7" ++
    "1b00dc81d099d9d20600a07553a7920dab090fe325a91cc700c0fef9023bcc0e7000b8e3c959422000c8829681607c65" ++
    "008012000735feffffffffffffffffff");

const dw_ifm = hexBytes("61f1e1115468ccc10716c0db6d415a0be0b32c04eabd018c8e9c5bd79e837145" ++
    "a74d1385a00633eea6e65b9224701fcb" ++
    "bb6e29e79ab5f4c0c1bfb14efc542a4e2ac4c7cbb60973364b34db57c5438a032a319a438ab1927a0109f722b62bec35" ++
    "0e96f3933acc7fa10d3ffaf83aae44e78ab2f53f35e60a5a6b3515f604136c7f623886ec43e5285afa211d31c5a9c3f1" ++
    "6f84390935858d26b4a5e19322aac1ea1cfd25c01d1fb81bc9b71ae10d6e6bfeb650d12e9d26f662ad8bfc0de2654a0c" ++
    "df849f70383d25e149ae50859f6e3c5526a0b7a9d835eea3f4129adc571364241bcceccc27b04e75c5f03f9057fed726" ++
    "2564b3d37f49db2b066d83d5f0b3bf82680de518dfe4eb645fbd934ea36993f0188a8913fa26e573b55ff1f3d72caeb4");

/// TFLite Micro's double-rounding output for that IFM; tflite-runtime
/// agrees on every byte.
const dw_ofm = hexBytes("0ba13811005c80eb7f09f37ff02a05f3c5dfaf6d2814ec25d9ffd982da85eff7" ++
    "80b376e1dd421ded01d30ef3f837501e" ++
    "10185e25b52cdc02556f7f7a113ed908110ee72ffc0b151c");

test "a Vela-compiled 3x3 stride-2 SAME depthwise conv writes TFLite Micro's output" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x50..][0..dw_flash.len], &dw_flash);
    @memcpy(memory.bytes[0x800..][0..dw_ifm.len], &dw_ifm);
    const result = try vela.run.run(&memory, &test_regions, &vela_depthwise);
    try std.testing.expectEqual(@as(u64, 0xD0), result.moved);
    try std.testing.expectEqual(@as(u64, 72), result.elements);
    try std.testing.expectEqualSlices(u8, &dw_ofm, memory.bytes[0x920..][0..dw_ofm.len]);
}

/// Depth multiplier > 1. Vela 3.12.0 accepts DEPTHWISE_CONV_2D with a
/// multiplier only when the IFM has one channel and the OFM has multiplier
/// channels (constraint_depth_multiplier); convert_depthwise_to_conv then
/// emits it as NPU_OP_CONV with the weights transposed, and every other
/// multiplier > 1 case stays on the CPU. So the NPU never sees a depthwise
/// op with a multiplier, and the CONV Vela emits for one must write TFLite
/// Micro's DEPTHWISE_CONV_2D output.
///
/// TFLite DEPTHWISE_CONV_2D, depth multiplier 8, 3x3 kernel, stride 1,
/// SAME padding, per-channel int8: 1x5x5x1 in (zero point -5) to 1x5x5x8
/// out (zero point 7). Vela emits it as NPU_OP_CONV: it DMAs flash 0x50
/// (0xD0 bytes) to region 1 offset 0xF0, pads one on every side, reads the
/// scale records at 0xF0 (0x50 bytes) and the weights at 0x140 (0x80
/// bytes), with the IFM at region 1 offset 0x000 and the OFM at 0x020.
/// The 336 bytes after the 32-byte driver header, as Vela emitted them.
const vela_depthwise_x8 = [_]u32{
    0x00000130, 0x00004030, 0x00000050, 0x00010131, 0x00004031, 0x000000F0,
    0x00004032, 0x000000D0, 0x00000010, 0x0001010F, 0x00004000, 0x00000000,
    0x00004001, 0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000,
    0x0004010B, 0x0004010C, 0x0004010A, 0x00000104, 0x00004006, 0x00000001,
    0x00004005, 0x00000005, 0x00004004, 0x00000001, 0xFFFB0109, 0x00010105,
    0x00000107, 0x00010100, 0x00010101, 0x00010103, 0x00010102, 0x0001011F,
    0x00004010, 0x00000020, 0x00004011, 0x00000000, 0x00004012, 0x00000000,
    0x00004013, 0x00000000, 0x0004011B, 0x0004011C, 0x0004011A, 0x00040112,
    0x00040111, 0x00070113, 0x00004016, 0x00000001, 0x00004015, 0x00000028,
    0x00004014, 0x00000008, 0x00070118, 0x00010114, 0x00020121, 0x00020120,
    0x00040122, 0x00010128, 0x00004020, 0x00000140, 0x00004021, 0x00000080,
    0x00010129, 0x00004022, 0x000000F0, 0x00004023, 0x00000050, 0x00000125,
    0xFF800126, 0x007F0127, 0x00050116, 0x00050115, 0x00070117, 0x000A010D,
    0x001E012D, 0x00000124, 0x0000012F, 0x00000011, 0x00000002, 0xFFFF0000,
};

/// The flash tensor from offset 0; the DMA copies 0xD0 bytes from 0x50.
const flash_x8 = hexBytes("0000000000000000000000000000000000000000000000000000000000000000" ++
    "00000000000000000000000000000000" ++
    "000000000000000000000000000000000000000000000000000000000000000031fbffffff52210978272d070000009e" ++
    "30986126dff7ffffff195e584a27b2fbffffff5a4d6b5c2710f7ffffff2affb16126c6f7ffffffd6424b4226defaffff" ++
    "ffbf81384226a7040000008e937d4a2732025c01acaaaa6aa539cff96000d4c6ffaa2a3f1eb723d2b27bfeffaada5f3e" ++
    "cbdfc9e477f8ffaafa1672073f8a6ce9faffaafaffaa3a5c0334208525f5fdffaa8aaec13c5704fcd9fdffaafaa3f5ab" ++
    "1bb54881fcffaafaffaa2acc1b56cf8886d8ffffaab20e30f5a17dc9f0ffff3f00c0f9ffcffa07f8ffffffffffffffff");

const ifm_x8 = hexBytes("61f1e1115468ccc10716c0db6d415a0be0b32c04eabd018c8e");

/// TFLite Micro's double-rounding output for that IFM; tflite-runtime
/// agrees on every byte.
const ofm_x8 = hexBytes("153e00e1243333d8e10ae15b80051e5403eb1604eefbe10e261025d81e25e2d5" ++
    "e61400050d1a20f2f29cfe1500f2e9f5" ++
    "c630d23716f130241d57fcc759f714e1d508da052dd110e03c23d7f71a0109e062f8f3eb08e1d009767f1df6c916ce04" ++
    "abe23bfb1611f4f200d621f2e37d17d7de01ed26e91e2300fa41130adc07152c8693f444b1ee29327e8a0feea02ebce1" ++
    "1099eb4c8400dcea118f0125d715d4f50217f60310dd061e37690fea0fe6ea25a211f81213c9382700d1eb07f6befa3d" ++
    "4c3ffae913bdd007");

test "a Vela-compiled depth-multiplier-8 depthwise conv writes TFLite Micro's output" {
    var memory = Memory{};
    @memcpy(memory.bytes[0..flash_x8.len], &flash_x8);
    @memcpy(memory.bytes[0x800..][0..ifm_x8.len], &ifm_x8);
    const result = try vela.run.run(&memory, &test_regions, &vela_depthwise_x8);
    try std.testing.expectEqual(@as(u64, 0xD0), result.moved);
    try std.testing.expectEqual(@as(u64, 200), result.elements);
    try std.testing.expectEqualSlices(u8, &ofm_x8, memory.bytes[0x820..][0..ofm_x8.len]);
}

/// Depth multiplier 2: TFLite DEPTHWISE_CONV_2D, 3x3 kernel, stride 2,
/// VALID padding, per-channel int8, 1x4x4x1 in (zero point -5) to 1x1x1x2
/// out (zero point 7). Vela emits it as NPU_OP_CONV, folding the stride-2
/// width into channels (IFM described as 3x2x2, kernel 3x2, no padding):
/// it DMAs flash 0x20 (0x60 bytes) to region 1 offset 0x20, reads the
/// scale records at 0x20 (0x20 bytes) and the weights at 0x40 (0x40
/// bytes), with the IFM at region 1 offset 0x000 and the OFM at 0x010.
/// The 336 bytes after the 32-byte driver header, as Vela emitted them.
const vela_depthwise_x2 = [_]u32{
    0x00000130, 0x00004030, 0x00000020, 0x00010131, 0x00004031, 0x00000020,
    0x00004032, 0x00000060, 0x00000010, 0x0001010F, 0x00004000, 0x00000000,
    0x00004001, 0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000,
    0x0002010B, 0x0002010C, 0x0001010A, 0x00010104, 0x00004006, 0x00000001,
    0x00004005, 0x00000004, 0x00004004, 0x00000002, 0xFFFB0109, 0x00010105,
    0x00000107, 0x00000100, 0x00000101, 0x00000103, 0x00000102, 0x0001011F,
    0x00004010, 0x00000010, 0x00004011, 0x00000000, 0x00004012, 0x00000000,
    0x00004013, 0x00000000, 0x0000011B, 0x0000011C, 0x0000011A, 0x00000112,
    0x00000111, 0x00010113, 0x00004016, 0x00000001, 0x00004015, 0x00000002,
    0x00004014, 0x00000002, 0x00070118, 0x00010114, 0x00020121, 0x00010120,
    0x00040122, 0x00010128, 0x00004020, 0x00000040, 0x00004021, 0x00000040,
    0x00010129, 0x00004022, 0x00000020, 0x00004023, 0x00000020, 0x00000125,
    0xFF800126, 0x007F0127, 0x00010116, 0x00010115, 0x00070117, 0x000A010D,
    0x001E012D, 0x00000124, 0x0000012F, 0x00000011, 0x00000002, 0xFFFF0000,
};

/// The flash tensor from offset 0; the DMA copies 0x60 bytes from 0x20.
const flash_x2 = hexBytes("0000000000000000000000000000000000000000000000000000000000000000" ++
    "12f7ffffffe77bd358273fffffffffe8" ++
    "638c53270000000000000000000000008300ec0fdd3f2e2eadecdbab4a8ad9c8f876e605846273f08479f9c41e95050c" ++
    "0a18c67f1ee01cc6a3fff9e3dffffff8ffffffffffffffffffffffffffffffff");

const ifm_x2 = hexBytes("61f1e1115468ccc10716c0db6d415a0b");

/// TFLite Micro's double-rounding output for that IFM; tflite-runtime
/// agrees on both bytes.
const ofm_x2 = hexBytes("2ad5");

test "a Vela-compiled depth-multiplier-2 depthwise conv writes TFLite Micro's output" {
    var memory = Memory{};
    @memcpy(memory.bytes[0..flash_x2.len], &flash_x2);
    @memcpy(memory.bytes[0x800..][0..ifm_x2.len], &ifm_x2);
    const result = try vela.run.run(&memory, &test_regions, &vela_depthwise_x2);
    try std.testing.expectEqual(@as(u64, 0x60), result.moved);
    try std.testing.expectEqual(@as(u64, 2), result.elements);
    try std.testing.expectEqualSlices(u8, &ofm_x2, memory.bytes[0x810..][0..ofm_x2.len]);
}

const vela = chip_root.periph.npu.vela;

/// A flat 4 KiB memory at bus address 0x1000 that refuses everything else.
const Memory = struct {
    bytes: [4096]u8 = @splat(0),

    const base: u32 = 0x1000;

    fn slot(self: *Memory, address: u32, len: usize) error{Refused}![]u8 {
        if (address < base or address - base + len > self.bytes.len) return error.Refused;
        return self.bytes[address - base ..][0..len];
    }

    pub fn read(self: *Memory, address: u32, into: []u8) error{Refused}!void {
        @memcpy(into, try self.slot(address, into.len));
    }

    pub fn write(self: *Memory, address: u32, bytes: []const u8) error{Refused}!void {
        @memcpy(try self.slot(address, bytes.len), bytes);
    }
};

const test_regions: vela.dma.Regions = .{ 0x1000, 0x1800, 0, 0, 0, 0, 0, 0 };

fn hexBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| @panic(@errorName(err));
    return out;
}

/// TFLite CONV_2D, 3x3 kernel, stride 2, SAME padding, per-channel int8:
/// 1x6x6x8 in (zero point -5) to 1x3x3x6 out (zero point 7). Vela pads one
/// row at the bottom and one column at the right (IFM_PAD_BOTTOM/RIGHT 1),
/// sets KERNEL_STRIDE 7 (both strides 2, part-kernel-first), DMAs flash
/// 0x40 (0x250 bytes) to region 1 offset 0x160, and runs the conv with the
/// IFM at region 1 offset 0x000 and the OFM at 0x120. The 336 bytes after
/// the 32-byte driver header, as Vela emitted them.
const vela_conv3x3 = [_]u32{
    0x00000130, 0x00004030, 0x00000040, 0x00010131, 0x00004031, 0x00000160,
    0x00004032, 0x00000250, 0x00000010, 0x0001010F, 0x00004000, 0x00000000,
    0x00004001, 0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000,
    0x0005010B, 0x0005010C, 0x0005010A, 0x00070104, 0x00004006, 0x00000001,
    0x00004005, 0x00000030, 0x00004004, 0x00000008, 0xFFFB0109, 0x00010105,
    0x00000107, 0x00000100, 0x00000101, 0x00010103, 0x00010102, 0x0001011F,
    0x00004010, 0x00000120, 0x00004011, 0x00000000, 0x00004012, 0x00000000,
    0x00004013, 0x00000000, 0x0002011B, 0x0002011C, 0x0002011A, 0x00020112,
    0x00020111, 0x00050113, 0x00004016, 0x00000001, 0x00004015, 0x00000012,
    0x00004014, 0x00000006, 0x00070118, 0x00010114, 0x00020121, 0x00020120,
    0x00070122, 0x00010128, 0x00004020, 0x000001A0, 0x00004021, 0x00000210,
    0x00010129, 0x00004022, 0x00000160, 0x00004023, 0x00000040, 0x00000125,
    0xFF800126, 0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x000A010D,
    0x001E012D, 0x00000124, 0x0000012F, 0x00000011, 0x00000002, 0xFFFF0000,
};

/// The 0x250 flash bytes from offset 0x40: 64 bytes of scale records, then
/// 528 bytes of weight stream.
const flash = hexBytes("27f5ffffff5629cf69273c09000000002da4522606f7fffffff6f4ef7428aefd" ++
    "ffffff62d1284026d8080000004630b3" ++
    "52269efaffffff723636592600000000680ddc010c009bd2a284a097b92700e047469087f6b6e40800338f5091efe20f" ++
    "405b36e53a60cdd43400d09a0d02782a6bebf6ff6c0515ac821acabb0f80ce4c05b28360c70a0038a5ab4dfa5b8aa100" ++
    "202e4da7b906d9330b00f04c714c0208dece42506e8a3d0f4ddbf0cff421bbcec0cf04f50f5f75ecc41636c305000000" ++
    "cf22e78156bf38c800bcdc662a0262af004056813d3ddb319707f0dbbc912aa153e0c1ff4f7838bfe5d9211105002622" ++
    "5129a4777fe500d0f2da44b38c80230b001febdb67f0907b13f8e1e4aba779b89d0070bdef4dfb13e1fcfbffa9bd995b" ++
    "1615a21d0ff0c8a6959414968b0600906395683fbbb27000f07d162a6e9615240400e7a15f7c1908b94e86e2b52bf0a4" ++
    "bf85f03f1005813530a579f30fddfcd6efdf64b65c000000091d3232bc37d998ac2bd0539753dc0900c082471022a175" ++
    "9103f0b9dd641140f884dcffaff4b882a00e4ff80000e8c54f29800c9c890050296abe07da47f5010062195998ea003b" ++
    "bea82767c8391cd93600208c12fd7a44c83bf5ff0ab3bc453647ce360fc0e0ce7776e0c3e70c00ddd30a947eaf2ba600" ++
    "508db0fe1097084003005c67b9d0c6a64e03752eb876f5651f60f06f8ba4d976654d76fb0f354f07d9d794353f000400" ++
    "c1e9ed3def33ed53f4390bb094ec791f00e0121c854a8589590b004018852a00ee8dcbbdc2e92ab86b03009cff7fe1ff" ++
    "01fcffffffffffffffffffffffffffff");

const test_ifm = hexBytes("61f1e1115468ccc10716c0db6d415a0be0b32c04eabd018c8e9c5bd79e837145" ++
    "a74d1385a00633eea6e65b9224701fcb" ++
    "bb6e29e79ab5f4c0c1bfb14efc542a4e2ac4c7cbb60973364b34db57c5438a032a319a438ab1927a0109f722b62bec35" ++
    "0e96f3933acc7fa10d3ffaf83aae44e78ab2f53f35e60a5a6b3515f604136c7f623886ec43e5285afa211d31c5a9c3f1" ++
    "6f84390935858d26b4a5e19322aac1ea1cfd25c01d1fb81bc9b71ae10d6e6bfeb650d12e9d26f662ad8bfc0de2654a0c" ++
    "df849f70383d25e149ae50859f6e3c5526a0b7a9d835eea3f4129adc571364241bcceccc27b04e75c5f03f9057fed726" ++
    "2564b3d37f49db2b066d83d5f0b3bf82680de518dfe4eb645fbd934ea36993f0188a8913fa26e573b55ff1f3d72caeb4");

/// TFLite Micro's double-rounding output for that IFM; tflite-runtime
/// agrees on every byte.
const test_ofm = hexBytes("80f813c1f280794d3680657f24bed27f154d808809802380807f34805ea74080" ++
    "14567fd9057ff61144807f803ce85dcd" ++
    "3fb5000f23a5");

fn makeValidInputs() Inputs {
    return .{
        .bases = .{
            .weight_base = 0,
            .weight_length = 16,
            .scale_base = 0,
            .scale_length = 10,
        },
        .maps = .{
            .ifm = .{ .precision = 1, .region = 1 },
            .ofm = .{ .precision = 1, .region = 1 },
        },
        .quant = .{
            .scale_region = 1,
            .activation_min = 0xFF80,
            .activation_max = 0x007F,
        },
        .kernel = .{},
        .conv = .{ .weight_region = 1, .ofm_blk_depth_m1 = 7 },
    };
}

test "adversarial max-u16 dims and huge block lengths are refused cleanly with zero leaks" {
    const gpa = std.testing.allocator;
    var memory = Memory{};

    // Max-u16 OFM/IFM dimensions (65536^3) must not overflow or allocate.
    var huge_ofm = makeValidInputs();
    huge_ofm.maps.ofm_width_m1 = 0xFFFF;
    huge_ofm.maps.ofm_height_m1 = 0xFFFF;
    huge_ofm.maps.ofm.depth_m1 = 0xFFFF;
    try std.testing.expectError(error.OperatorNotModelled, run(gpa, &memory, &test_regions, huge_ofm, false));

    // Small OFM (1x1x16), small IFM (0x0x65536 via large padding), huge kernel (65536x65536) -> layout volume overflow.
    var huge_layout = makeValidInputs();
    huge_layout.maps.ofm.depth_m1 = 15;
    huge_layout.maps.ifm.depth_m1 = 0xFFFF;
    huge_layout.maps.ifm_pad = .{ .top = 0xFFFF, .bottom = 0xFFFF, .left = 0xFFFF, .right = 0xFFFF };
    huge_layout.kernel.width_m1 = 0xFFFF;
    huge_layout.kernel.height_m1 = 0xFFFF;
    try std.testing.expectError(error.BadWeights, run(gpa, &memory, &test_regions, huge_layout, false));

    // Huge weight_length (maxInt(u32)) rejected before allocation.
    var huge_wlen = makeValidInputs();
    huge_wlen.bases.weight_length = std.math.maxInt(u32);
    try std.testing.expectError(error.AddressTooHigh, run(gpa, &memory, &test_regions, huge_wlen, false));

    // Huge scale_length (maxInt(u32)) rejected before allocation (provide valid 1x1x1x1 depthwise weights).
    var huge_slen = makeValidInputs();
    huge_slen.bases.scale_length = std.math.maxInt(u32);
    var tiny_buf: [20]u8 = undefined;
    const valid_tiny = buildZeroWeights(&tiny_buf, 32);
    @memcpy(memory.bytes[0x800..][0..valid_tiny.len], valid_tiny);
    huge_slen.bases.weight_length = valid_tiny.len;
    try std.testing.expectError(error.AddressTooHigh, run(gpa, &memory, &test_regions, huge_slen, true));
}

test "crafted huge zero-run weight stream in guest memory is refused as BadWeights with zero leaks" {
    const gpa = std.testing.allocator;
    var memory = Memory{};
    // 1x1x1 depthwise expects 32 padded weights; craft an 11-byte stream decoding 271 weights.
    var run_buf: [16]u8 = undefined;
    const huge_run = buildHugeZeroRun(&run_buf, 2);
    @memcpy(memory.bytes[0x800..][0..huge_run.len], huge_run);
    var inputs = makeValidInputs();
    inputs.bases.weight_length = huge_run.len;
    try std.testing.expectError(error.BadWeights, run(gpa, &memory, &test_regions, inputs, true));
}

test "overflowing row stride in single-tile NHWC gather returns AddressTooHigh" {
    const gpa = std.testing.allocator;
    var memory = Memory{};
    var tiny_buf: [20]u8 = undefined;
    const valid_tiny = buildZeroWeights(&tiny_buf, 32);
    @memcpy(memory.bytes[0x800..][0..valid_tiny.len], valid_tiny);
    var inputs = makeValidInputs();
    inputs.maps.ofm_height_m1 = 1;
    inputs.maps.ifm.height0_m1 = 1;
    inputs.quant.ifm_stride = .{ .x = 1, .y = std.math.maxInt(u32) };
    inputs.bases.weight_length = valid_tiny.len;
    inputs.bases.ifm[0] = std.math.maxInt(u64);
    try std.testing.expectError(error.AddressTooHigh, run(gpa, &memory, &test_regions, inputs, true));
}

fn pushBits(buf: []u8, pos: *usize, value: u32, len: u5) void {
    var i: u5 = 0;
    while (i < len) : (i += 1) {
        if (((value >> i) & 1) != 0) buf[pos.* >> 3] |= @as(u8, 1) << @intCast(pos.* & 7);
        pos.* += 1;
    }
}

fn buildZeroWeights(buf: []u8, count: u32) []const u8 {
    @memset(buf, 0);
    var pos: usize = 0;
    pushBits(buf, &pos, 6, 3); // zdiv_disable
    pushBits(buf, &pos, count - 1, 15);
    pushBits(buf, &pos, 7, 3); // uncompressed
    pushBits(buf, &pos, 0, 1); // trunc
    pushBits(buf, &pos, 1, 1); // new_palette
    pushBits(buf, &pos, 0, 13); // direct_offset=0, size=0, bits=2
    for (0..count) |_| {
        pushBits(buf, &pos, 0, 2);
    }
    pushBits(buf, &pos, 7, 3); // EOS
    return buf[0 .. (pos + 7) >> 3];
}

fn buildHugeZeroRun(buf: []u8, extra_chunks: usize) []const u8 {
    @memset(buf, 0);
    var pos: usize = 0;
    pushBits(buf, &pos, 3, 3); // zdiv = 3
    pushBits(buf, &pos, 0, 15); // nvalues = 1
    pushBits(buf, &pos, 7, 3); // uncompressed
    pushBits(buf, &pos, 0, 1); // trunc
    pushBits(buf, &pos, 1, 1); // new_palette
    pushBits(buf, &pos, 0, 13); // palette header (bits = 2)
    pushBits(buf, &pos, 0xFF, 8);
    pushBits(buf, &pos, 0xFF, 8);
    pushBits(buf, &pos, 0, 2);
    for (0..extra_chunks) |_| {
        pushBits(buf, &pos, 0xFF, 8);
    }
    pushBits(buf, &pos, 0, 8);
    pushBits(buf, &pos, 7, 3);
    pushBits(buf, &pos, 7, 3);
    pushBits(buf, &pos, 7, 3); // EOS
    return buf[0 .. (pos + 7) >> 3];
}

test "convop supports INT40 acc_format (1) and global_scale OFM_SCALE" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x40..][0..flash.len], &flash);
    @memcpy(memory.bytes[0x800..][0..test_ifm.len], &test_ifm);

    var acc_words = vela_conv3x3;
    for (&acc_words) |*w| {
        if ((w.* & 0xC3FF) == 0x0124) {
            w.* = (1 << 16) | 0x0124;
        }
    }
    const acc_res = try vela.run.run(&memory, &test_regions, &acc_words);
    try std.testing.expectEqual(@as(u64, 54), acc_res.elements);
    try std.testing.expectEqualSlices(u8, &test_ofm, memory.bytes[0x920..][0..test_ofm.len]);

    var gs_mem = Memory{};
    @memcpy(gs_mem.bytes[0x40..][0..flash.len], &flash);
    @memcpy(gs_mem.bytes[0x800..][0..test_ifm.len], &test_ifm);
    var gs_stream = [_]u32{
        (30 << 16) | 0x4024, 1 << 30,
    } ++ vela_conv3x3;
    for (&gs_stream) |*w| {
        if ((w.* & 0xC3FF) == 0x0114) {
            w.* |= (1 << 8) << 16;
        }
    }
    for (0..gs_stream.len - 1) |i| {
        if ((gs_stream[i] & 0xC3FF) == 0x4023) {
            gs_stream[i + 1] = 0;
        }
    }
    const gs_res = try vela.run.run(&gs_mem, &test_regions, &gs_stream);
    try std.testing.expectEqual(@as(u64, 54), gs_res.elements);
}
