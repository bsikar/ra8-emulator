//! Elementwise MUL (NPU_OP_ELEMENTWISE mode 0, Ethos-U55 TRM
//! 102420_0200_02 cmd0 0x006) for signed int8 and int32 tensors.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const round = @import("round.zig");
const span = @import("span.zig");

const chip_root = @import("../../../root.zig");

pub const mode_mul: u16 = 0;

pub const Error = minmax.Error;
pub const Inputs = minmax.Inputs;

const global_scale: u16 = 1 << 8;

/// Ceiling on OFM elements evaluated per MUL op.
pub const max_elements: u64 = 16 * 1024 * 1024;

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
    if (!lut.supported(q.activation, ofm) or !lut.validBounds(q, ofm)) return error.OperatorNotModelled;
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
    if (@as(u64, shape.height) * shape.width * shape.depth > max_elements) return error.OperatorNotModelled;
    var written: u64 = 0;
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            written += try runPixel(memory, regions, inputs, cfg, zp, table, @intCast(y), @intCast(x), shape.depth);
        }
    }
    return written;
}

fn runPixel(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    cfg: Config,
    zp: ZeroPoints,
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
        const n = span.binaryChunkLen(c, depth, cfg.ifm, cfg.ifm2, cfg.ofm, flags);
        const loaded = n > 1 and
            span.loadBinaryChunk(memory, regions, inputs, cfg.ifm, cfg.ifm2, cfg.ofm, y, x, c, n, &chunk);
        if (loaded) {
            shadeChunk(cfg, zp, inputs.quant, table, &chunk, &out_buf);
            if (span.tryWriteChunk(memory, chunk.o_at, out_buf[0 .. n * cfg.ofm.size])) {
                c += n;
                continue;
            }
        }
        for (0..n) |i| {
            try stepElement(memory, regions, inputs, cfg, zp, table, y, x, c + @as(u32, @intCast(i)));
        }
        c += n;
    }
    return depth;
}

fn shadeChunk(
    cfg: Config,
    zp: ZeroPoints,
    q: anytype,
    table: *const lut.Table,
    chunk: *const span.BinaryChunk,
    out_buf: *[span.max_bytes]u8,
) void {
    const shift: u6 = @intCast(q.ofm_scale.shift);
    for (0..chunk.count) |i| {
        const a = chunk.getA(i, cfg.ifm);
        const b = chunk.getB(i, cfg.ifm2);
        const scaled: i128 = if (cfg.ifm.size == 4)
            (if (shift == 0) @as(i128, a) * b else round.applySigned(a, b, shift, cfg.rounding))
        else
            round.apply(@as(i64, a - zp.a) * (b - zp.b), q.ofm_scale.scale, shift, cfg.rounding);
        span.packElement(out_buf, i, cfg.ofm, lut.finalize(scaled, zp.o, cfg.ofm, q, table));
    }
}

const vela = chip_root.periph.npu.vela;

const mul = vela.mul;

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

test "the product is scaled, offset by the OFM zero point and clamped" {
    // Scale 2^30 with shift 31 halves: 6 * 7 = 42, so 21, plus 5.
    try std.testing.expectEqual(@as(i32, 26), mul.product(6, 7, 1 << 30, 31, .double, 5, -128, 127));
    try std.testing.expectEqual(@as(i32, 10), mul.product(100, 100, 1 << 30, 30, .double, 0, -10, 10));
    try std.testing.expectEqual(@as(i32, -10), mul.product(-100, 100, 1 << 30, 30, .double, 0, -10, 10));
}

/// A real Vela 3.12.0 stream (ethos-u55-256): TFLite MUL, int8 1x4x4x8,
/// IFM scale 0.05 zero point -3, IFM2 scale 0.08 zero point 4, OFM scale
/// 0.11 zero point 7. OFM_SCALE is 0x4A790500 with shift 35 and
/// OFM_PRECISION 0x0101 (signed int8, global scale, TFL rounding). IFM at
/// region 1 offset 0x00, IFM2 at 0x80 and the OFM over the IFM. The 324
/// bytes after the 32-byte driver header, as Vela emitted them.
const vela_mul = [_]u32{
    0x00234024, 0x4A790500, 0x0001010F, 0x00004000, 0x00000000, 0x00004001,
    0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000, 0x0003010B,
    0x0003010C, 0x0003010A, 0x00070104, 0x00004006, 0x00000001, 0x00004005,
    0x00000020, 0x00004004, 0x00000008, 0xFFFD0109, 0x00010105, 0x00000107,
    0x0001011F, 0x00004010, 0x00000000, 0x00004011, 0x00000000, 0x00004012,
    0x00000000, 0x00004013, 0x00000000, 0x0003011B, 0x0003011C, 0x0003011A,
    0x00030112, 0x00030111, 0x00070113, 0x00004016, 0x00000001, 0x00004015,
    0x00000020, 0x00004014, 0x00000008, 0x00070118, 0x01010114, 0x00000125,
    0xFF800126, 0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x002E010D,
    0x002E012D, 0x000A018D, 0x00000124, 0x0001018F, 0x00004080, 0x00000080,
    0x00004081, 0x00000000, 0x00004082, 0x00000000, 0x00004083, 0x00000000,
    0x0003018B, 0x0003018C, 0x0003018A, 0x00004086, 0x00000001, 0x00004085,
    0x00000020, 0x00004084, 0x00000008, 0x00040189, 0x00010185, 0x00000180,
    0x0000012F, 0x00000006, 0xFFFF0000,
};

const test_ifm = hexBytes("2a9f51c22ae7967808a97e5b84a999d6e72d3b1df174dfe9e6707c6d1637e984" ++
    "174c9b660b065ab277ae3d582796310b" ++
    "7db4b8cd567a77c6362ed14427c9d8a5e64516f455c9afb6f07b0d255705129dcb693dd5194a8d67c5b4677aaa640c10" ++
    "f83917c7a139ddee77d397324fe25e34ba5902c52cb4d7d2b9ec7c3a28ef2531");

const test_ifm2 = hexBytes("ae7ea7bbe142a8fa6ceb621a4e9ee5d0eac6e31cf8b9bf8c808ac546762fb259" ++
    "a62d998dd6331a0ca8765bba4f93b255" ++
    "43ecd8f84a3710ae94f3094d0d18b867d45d2fc6004b9f22c89efac3a04034582aa73c34e1d369ae9f997999d3f64d9d" ++
    "da1b24538fec621e6b56765200d0e11053f9039e25b3f89511b832758a68cb52");

/// TFLite Micro's int8 MUL for those inputs; tflite-runtime agrees on every
/// byte.
const test_ofm = hexBytes("8080807fced57fda31537f52807f78511c9bbd230c80525e7580807f6f624380" ++
    "ae7d7f80f01651f180807f807a7f8030" ++
    "7f47751c7f7f3c7f80e9ff7f15e16d802f7f2e1bfa817fba238001a880182c80c2807fc1e38080807f7f7f807fd32fc0" ++
    "0f3925807fd39af97f8a807ffb3a8c1f80e2077f3f7f187fe7367f7f80d4b47f");

test "a Vela-compiled MUL writes TFLite Micro's output" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x800..0x880], &test_ifm);
    @memcpy(memory.bytes[0x880..0x900], &test_ifm2);
    const result = try vela.run.run(&memory, &test_regions, &vela_mul);
    try std.testing.expectEqual(@as(u64, 128), result.elements);
    try std.testing.expectEqualSlices(u8, &test_ofm, memory.bytes[0x800..0x880]);
}

test "a MUL with per-channel scale or an activation function is not modelled" {
    var memory = Memory{};
    var words = vela_mul;
    words[46] = 0x00010114; // OFM_PRECISION without b8 (global scale)
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &test_regions, &words));
    words = vela_mul;
    words[47] = 0x00030125; // ACTIVATION tanh
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &test_regions, &words));
}

test "MUL rejects huge OFM shapes exceeding max_elements without hanging" {
    var memory = Memory{};
    var huge = mul.Inputs{ .bases = .{}, .maps = .{}, .quant = .{} };
    huge.maps.ifm = .{ .precision = 0x0001 };
    huge.maps.ifm2 = .{ .precision = 0x0001 };
    huge.maps.ofm = .{ .precision = 0x0101, .depth_m1 = 0xFFFF };
    huge.maps.ofm_height_m1 = 0xFFFF;
    huge.maps.ofm_width_m1 = 0xFFFF;
    huge.quant.activation_min = 0xFF80;
    huge.quant.activation_max = 0x007F;
    try std.testing.expectError(error.OperatorNotModelled, mul.run(&memory, &test_regions, huge));
}
