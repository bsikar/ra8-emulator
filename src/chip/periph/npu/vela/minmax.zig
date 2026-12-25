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
const span = @import("span.zig");

const chip_root = @import("../../../root.zig");

const mode_min: u16 = 3;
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
    if (!lut.supported(inputs.quant.activation, fmts.ofm) or
        !lut.validBounds(inputs.quant, fmts.ofm)) return error.OperatorNotModelled;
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
    const max_end: u64 = @as(u64, std.math.maxInt(u32)) + 1;
    if (at < offset or at > std.math.maxInt(u32) or size > max_end - at) return error.AddressTooHigh;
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

const broadcast_h: u16 = 1 << 0;
const broadcast_w: u16 = 1 << 1;
const broadcast_c: u16 = 1 << 2;
pub const broadcast_reverse: u16 = 1 << 6;
const broadcast_scalar: u16 = 1 << 7;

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
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            written += try runPixel(memory, regions, mode, inputs, fmts, table, @intCast(y), @intCast(x), shape.depth);
        }
    }
    return written;
}

fn runPixel(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    fmts: Formats,
    table: *const lut.Table,
    y: u32,
    x: u32,
    depth: u32,
) Error!u64 {
    var chunk: span.BinaryChunk = undefined;
    var out_buf: [span.max_bytes]u8 = undefined;
    const flags = inputs.maps.ifm2_broadcast;
    var c: u32 = 0;
    while (c < depth) {
        const n = span.binaryChunkLen(c, depth, fmts.ifm, fmts.ifm2, fmts.ofm, flags);
        const loaded = n > 1 and
            span.loadBinaryChunk(memory, regions, inputs, fmts.ifm, fmts.ifm2, fmts.ofm, y, x, c, n, &chunk);
        if (loaded) {
            shadeChunk(mode, fmts, inputs.quant, table, &chunk, &out_buf);
            if (span.tryWriteChunk(memory, chunk.o_at, out_buf[0 .. n * fmts.ofm.size])) {
                c += n;
                continue;
            }
        }
        for (0..n) |i| {
            try stepElement(memory, regions, mode, inputs, fmts, table, y, x, c + @as(u32, @intCast(i)));
        }
        c += n;
    }
    return depth;
}

fn shadeChunk(
    mode: u16,
    fmts: Formats,
    q: quant.State,
    table: *const lut.Table,
    chunk: *const span.BinaryChunk,
    out_buf: *[span.max_bytes]u8,
) void {
    for (0..chunk.count) |i| {
        const a = chunk.getA(i, fmts.ifm);
        const b = chunk.getB(i, fmts.ifm2);
        const picked = if (mode == mode_min) @min(a, b) else @max(a, b);
        span.packElement(out_buf, i, fmts.ofm, lut.finalize(picked, 0, fmts.ofm, q, table));
    }
}

const vela = chip_root.periph.npu.vela;

const minmax = vela.minmax;

const Memory = struct {
    bytes: [0x400]u8 = @splat(0),
    pub fn read(self: *@This(), at: u32, out: []u8) error{Refused}!void {
        if (at + out.len > self.bytes.len) return error.Refused;
        @memcpy(out, self.bytes[at..][0..out.len]);
    }
    pub fn write(self: *@This(), at: u32, data: []const u8) error{Refused}!void {
        if (at + data.len > self.bytes.len) return error.Refused;
        @memcpy(self.bytes[at..][0..data.len], data);
    }
};

/// A 1x2x4 int8 NHWC elementwise setup: IFM at 0x000, IFM2 at 0x100,
/// OFM at 0x200, all in region 0, clamp -128..127.
fn test_inputs() minmax.Inputs {
    var maps = vela.fm.State{};
    for ([_]*vela.fm.Map{ &maps.ifm, &maps.ifm2, &maps.ofm }) |map| {
        map.* = .{ .width0_m1 = 1, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 3, .precision = 1 };
    }
    maps.ofm_width_m1 = 1;
    maps.ofm_height_m1 = 0;
    const stride = vela.quant.Stride{ .x = 4, .y = 8, .c = 1 };
    const q = vela.quant.State{
        .activation_min = 0xFF80,
        .activation_max = 0x007F,
        .ifm_stride = stride,
        .ifm2_stride = stride,
        .ofm_stride = stride,
    };
    var bases: @FieldType(minmax.Inputs, "bases") = .{};
    bases.ifm = .{ 0x000, 0, 0, 0 };
    bases.ifm2 = .{ 0x100, 0, 0, 0 };
    bases.ofm = .{ 0x200, 0, 0, 0 };
    return .{ .bases = bases, .maps = maps, .quant = q };
}

const test_a = [8]i8{ -5, 3, 100, -128, 0, 7, -1, 127 };

const test_b = [8]i8{ 2, -3, 50, -127, 0, 9, -2, -128 };

fn fill(memory: *Memory) void {
    for (test_a, 0..) |v, i| {
        memory.bytes[i] = @bitCast(v);
    }
    for (test_b, 0..) |v, i| {
        memory.bytes[0x100 + i] = @bitCast(v);
    }
}

test "MIN writes the smaller signed element of each pair" {
    var memory = Memory{};
    fill(&memory);
    const regions: vela.dma.Regions = @splat(0);
    try std.testing.expectEqual(@as(u64, 8), try minmax.run(&memory, &regions, minmax.mode_min, test_inputs()));
    for (0..8) |i| {
        try std.testing.expectEqual(@min(test_a[i], test_b[i]), @as(i8, @bitCast(memory.bytes[0x200 + i])));
    }
}

test "MAX writes the larger element and honours the region base" {
    var memory = Memory{};
    for (test_a, 0..) |v, i| {
        memory.bytes[0x40 + i] = @bitCast(v);
    }
    for (test_b, 0..) |v, i| {
        memory.bytes[0x140 + i] = @bitCast(v);
    }
    var regions: vela.dma.Regions = @splat(0);
    regions[2] = 0x40;
    var setup = test_inputs();
    setup.maps.ifm.region = 2;
    setup.maps.ifm2.region = 2;
    _ = try minmax.run(&memory, &regions, minmax.mode_max, setup);
    for (0..8) |i| {
        try std.testing.expectEqual(@max(test_a[i], test_b[i]), @as(i8, @bitCast(memory.bytes[0x200 + i])));
    }
}

test "the activation clamp bounds the result" {
    try std.testing.expectEqual(@as(i32, 10), minmax.combine(minmax.mode_max, 3, 90, -10, 10));
    try std.testing.expectEqual(@as(i32, -10), minmax.combine(minmax.mode_min, -50, 4, -10, 10));
    try std.testing.expectEqual(@as(i32, 4), minmax.combine(minmax.mode_min, 7, 4, -10, 10));
}

test "cases the TRM leaves open are refused, not guessed" {
    var memory = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    var mixed = test_inputs();
    mixed.maps.ifm2.zero_point = 5;
    try std.testing.expectError(error.OperatorNotModelled, minmax.run(&memory, &regions, minmax.mode_min, mixed));
    var sig = test_inputs();
    sig.quant.activation = 0x04;
    try std.testing.expectError(error.OperatorNotModelled, minmax.run(&memory, &regions, minmax.mode_max, sig));
    try std.testing.expectError(error.OperatorNotModelled, minmax.run(&memory, &regions, 1, test_inputs()));
}

test "the runner executes an elementwise MAX and counts its elements" {
    var memory = Memory{};
    fill(&memory);
    const regions: vela.dma.Regions = @splat(0);
    // Shapes, precision, strides, bases, clamp, then ELEMENTWISE mode 4 and STOP.
    const words = [_]u32{
        0x0001_010A, 0x0003_0104, 0x0001_0105, 0x0001_018A, 0x0001_0185,
        0x0001_011A, 0x0001_0111, 0x0003_0113, 0x0001_0114, 0xFF80_0126,
        0x007F_0127, 0x0000_4004, 0x0000_0004, 0x0000_4005, 0x0000_0008,
        0x0000_4084, 0x0000_0004, 0x0000_4085, 0x0000_0008, 0x0000_4014,
        0x0000_0004, 0x0000_4015, 0x0000_0008, 0x0000_4080, 0x0000_0100,
        0x0000_4010, 0x0000_0200, 0x0004_0006, 0x0000_0000,
    };
    const result = try vela.run.run(&memory, &regions, &words);
    try std.testing.expectEqual(@as(u64, 8), result.elements);
    for (0..8) |i| {
        try std.testing.expectEqual(@max(test_a[i], test_b[i]), @as(i8, @bitCast(memory.bytes[0x200 + i])));
    }
}

test "a scalar IFM2 is compared against every IFM element" {
    var memory = Memory{};
    fill(&memory);
    const regions: vela.dma.Regions = @splat(0);
    var setup = test_inputs();
    setup.maps.ifm2_broadcast = minmax.broadcast_scalar;
    setup.maps.ifm2_scalar = @bitCast(@as(i16, -2));
    _ = try minmax.run(&memory, &regions, minmax.mode_max, setup);
    for (0..8) |i| {
        try std.testing.expectEqual(@max(test_a[i], -2), @as(i8, @bitCast(memory.bytes[0x200 + i])));
    }
}

test "broadcasting W and C reuses IFM2 element (0, 0, 0)" {
    var memory = Memory{};
    fill(&memory);
    const regions: vela.dma.Regions = @splat(0);
    var setup = test_inputs();
    setup.maps.ifm2_broadcast = minmax.broadcast_w | minmax.broadcast_c;
    _ = try minmax.run(&memory, &regions, minmax.mode_min, setup);
    for (0..8) |i| {
        try std.testing.expectEqual(@min(test_a[i], test_b[0]), @as(i8, @bitCast(memory.bytes[0x200 + i])));
    }
}

test "broadcasting C alone keeps IFM2's x and repeats its channel 0" {
    var memory = Memory{};
    fill(&memory);
    const regions: vela.dma.Regions = @splat(0);
    var setup = test_inputs();
    setup.maps.ifm2_broadcast = minmax.broadcast_c;
    _ = try minmax.run(&memory, &regions, minmax.mode_max, setup);
    // IFM2 x stride is 4, so column 1 reads b[4].
    for (0..8) |i| {
        try std.testing.expectEqual(@max(test_a[i], test_b[(i / 4) * 4]), @as(i8, @bitCast(memory.bytes[0x200 + i])));
    }
}

test "location rejects u64-max region base without overflow and run rejects inverted activation bounds" {
    const high_regions = vela.dma.Regions{ std.math.maxInt(u64) - 1, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.AddressTooHigh, minmax.location(&high_regions, 0, 0, 4));
    var mem = Memory{};
    var bad = test_inputs();
    bad.quant.activation_min = 20;
    bad.quant.activation_max = 10;
    const zero_regions = vela.dma.Regions{ 0, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.OperatorNotModelled, minmax.run(&mem, &zero_regions, minmax.mode_max, bad));
}

test "shifted-overlap elementwise MAX falls back cleanly to exact per-element order" {
    var mem = Memory{};
    for (0..64) |i| {
        mem.bytes[i] = @truncate(i *% 31 +% 5);
    }
    var ref_mem = mem;
    const regions = dma.Regions{ 0, 0, 0, 0, 0, 0, 0, 0 };
    var inputs = Inputs{ .bases = .{}, .maps = .{}, .quant = .{} };
    inputs.bases.ifm[0] = 0;
    inputs.bases.ifm2[0] = 32;
    inputs.bases.ofm[0] = 1; // shifted +1 byte overlap with IFM!
    inputs.maps.ifm = .{ .width0_m1 = 0, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 23, .precision = 1 };
    inputs.maps.ifm2 = .{ .width0_m1 = 0, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 23, .precision = 1 };
    inputs.maps.ofm = .{ .width0_m1 = 0, .height0_m1 = 0, .height1_m1 = 0, .depth_m1 = 23, .precision = 1 };
    inputs.quant.activation_min = @bitCast(@as(i16, -128));
    inputs.quant.activation_max = 127;

    _ = try minmax.run(&mem, &regions, minmax.mode_max, inputs);
    const fmts = try supported(inputs);
    const empty = lut.Table{};
    for (0..24) |c| {
        try stepElement(&ref_mem, &regions, minmax.mode_max, inputs, fmts, &empty, 0, 0, @intCast(c));
    }
    try std.testing.expectEqualSlices(u8, ref_mem.bytes[0..64], mem.bytes[0..64]);
}
