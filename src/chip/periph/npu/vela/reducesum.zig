//! NPU_OP_POOL in REDUCE_SUM mode (pooling_mode 2): sums IFM values across
//! channels for each output pixel (y, x), applies optional global OFM_SCALE
//! under the configured rounding mode, adds OFM_ZERO_POINT and finalizes
//! through clamping or LUT activation.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const pool = @import("pool.zig");
const round = @import("round.zig");
const span = @import("span.zig");

const chip_root = @import("../../../root.zig");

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
    if (!lut.supported(inputs.quant.activation, ofm) or
        !lut.validBounds(inputs.quant, ofm)) return error.OperatorNotModelled;
    const scaled = maps.ofm.precision & global_scale != 0;
    if (scaled and inputs.quant.ofm_scale.shift > 63) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ofm = ofm, .rounding = rounding, .scaled = scaled };
}

fn sumChannels(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: pool.Inputs,
    f: addr.Format,
    ifm_zp: i32,
    y: u32,
    x: u32,
    depth: u32,
) Error!i64 {
    const maps = inputs.maps;
    const q = inputs.quant;
    var buf: [span.max_bytes]u8 = undefined;
    var sum: i64 = -@as(i64, ifm_zp) * @as(i64, depth);
    var c: u32 = 0;
    while (c < depth) {
        const n = @min(span.contiguous(c, depth, f.layout), span.tile_elems);
        const bytes = n * f.size;
        const off = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, f, y, x, c);
        const at = try minmax.location(regions, maps.ifm.region, off, bytes);
        memory.read(at, buf[0..bytes]) catch return error.Refused;
        for (0..n) |i| {
            sum += span.unpackElement(&buf, i, f);
        }
        c += n;
    }
    return sum;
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
    const sum = try sumChannels(memory, regions, inputs, cfg.ifm, ifm_zp, y, x, ifm_depth);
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

const vela = chip_root.periph.npu.vela;

const Memory = struct {
    bytes: [4096]u8 = @splat(0),

    pub fn read(self: *Memory, address: u32, into: []u8) error{Refused}!void {
        if (address + into.len > self.bytes.len) return error.Refused;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    pub fn write(self: *Memory, address: u32, bytes: []const u8) error{Refused}!void {
        if (address + bytes.len > self.bytes.len) return error.Refused;
        @memcpy(self.bytes[address..][0..bytes.len], bytes);
    }
};

test "REDUCE_SUM sums int32 channels into int32 and scaled int8 outputs" {
    var mem = Memory{};
    // 1x2x4 int32 IFM at 0x000: pixel 0 = [100, 200, 300, 400] (sum=1000), pixel 1 = [-50, 25, -75, -100] (sum=-200).
    const vals = [_]i32{ 100, 200, 300, 400, -50, 25, -75, -100 };
    for (vals, 0..) |v, i| {
        std.mem.writeInt(i32, mem.bytes[i * 4 ..][0..4], v, .little);
    }
    const regions: vela.dma.Regions = @splat(0);
    const table = vela.lut.Table{};
    var inputs = vela.pool.Inputs{
        .bases = .{ .ifm = .{ 0, 0, 0, 0 }, .ofm = .{ 0x200, 0, 0, 0 } },
        .maps = .{
            .ifm = .{ .width0_m1 = 1, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 3, .precision = 0x09 },
            .ofm = .{ .width0_m1 = 1, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 0, .precision = 0x8105 },
            .ofm_width_m1 = 1,
            .ofm_height_m1 = 0,
        },
        .quant = .{
            .ofm_scale = .{ .scale = 1, .shift = 0 },
            .ifm_stride = .{ .x = 16, .y = 32, .c = 4 },
            .ofm_stride = .{ .x = 4, .y = 8, .c = 4 },
        },
        .kernel = .{ .width_m1 = 0, .height_m1 = 0, .stride = 0 },
    };
    const written32 = try vela.reducesum.run(&mem, &regions, inputs, &table);
    try std.testing.expectEqual(@as(u64, 2), written32);
    try std.testing.expectEqual(@as(i32, 1000), std.mem.readInt(i32, mem.bytes[0x200..0x204], .little));
    try std.testing.expectEqual(@as(i32, -200), std.mem.readInt(i32, mem.bytes[0x204..0x208], .little));

    // Scaled int32 -> int8 (divide by 16 via scale=1<<30, shift=34, ofm_zp=2): 1000/16+2=65, -200/16+2=-11.
    inputs.maps.ofm.precision = 0x0101;
    inputs.maps.ofm.zero_point = 2;
    inputs.quant.activation_min = 0xFF80;
    inputs.quant.activation_max = 0x007F;
    inputs.quant.ofm_scale = .{ .scale = 1 << 30, .shift = 34 };
    inputs.quant.ofm_stride = .{ .x = 1, .y = 2, .c = 1 };
    const written8 = try vela.reducesum.run(&mem, &regions, inputs, &table);
    try std.testing.expectEqual(@as(u64, 2), written8);
    try std.testing.expectEqual(@as(i8, 65), @as(i8, @bitCast(mem.bytes[0x200])));
    try std.testing.expectEqual(@as(i8, -11), @as(i8, @bitCast(mem.bytes[0x201])));
}
