//! Elementwise ADD and SUB (NPU_OP_ELEMENTWISE modes 1 and 2, Ethos-U55
//! TRM 102420_0200_02 cmd0 0x006) for signed int8 and int32 tensors.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const round = @import("round.zig");
const span = @import("span.zig");

const chip_root = @import("../../../root.zig");

pub const mode_add: u16 = 1;
pub const mode_sub: u16 = 2;

pub const Error = minmax.Error;
pub const Inputs = minmax.Inputs;

const global_scale: u16 = 1 << 8;

/// Ceiling on OFM elements evaluated per ADD/SUB op.
pub const max_elements: u64 = 16 * 1024 * 1024;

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

    fn scaled(self: Operands, value: i32, is_a: bool) i128 {
        return switch (self) {
            .simplified => |s| @as(i128, value) * @as(i128, if (is_a) s.a else s.b),
            .advanced => |s| if (s.scale_a == is_a)
                round.apply(@as(i64, value) << 20, s.scale, s.shift, .double)
            else
                @as(i128, value) << 19,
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
    if (!lut.supported(q.activation, ofm) or !lut.validBounds(q, ofm)) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ifm2 = ifm2, .ofm = ofm, .rounding = rounding };
}

fn combineScaled(mode: u16, reversed: bool, left: i128, right: i128) i64 {
    const raw: i128 = if (mode == mode_sub) (if (reversed) right - left else left - right) else left + right;
    return @intCast(std.math.clamp(raw, std.math.minInt(i64), std.math.maxInt(i64)));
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
    const raw = combineScaled(mode, false, operands.scaled(a, true), operands.scaled(b, false));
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
    const raw = combineScaled(mode, reversed, operands.scaled(a - zp.a, true), operands.scaled(b - zp.b, false));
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
    if (@as(u64, shape.height) * shape.width * shape.depth > max_elements) return error.OperatorNotModelled;
    var written: u64 = 0;
    const ctx = RunCtx{
        .mode = mode,
        .inputs = inputs,
        .cfg = cfg,
        .operands = operands,
        .zp = zp,
        .table = table,
    };
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            written += try runPixel(memory, regions, ctx, @intCast(y), @intCast(x), shape.depth);
        }
    }
    return written;
}

const RunCtx = struct {
    mode: u16,
    inputs: Inputs,
    cfg: Config,
    operands: Operands,
    zp: ZeroPoints,
    table: *const lut.Table,
};

fn runPixel(memory: anytype, regions: *const dma.Regions, ctx: RunCtx, y: u32, x: u32, depth: u32) Error!u64 {
    var chunk: span.BinaryChunk = undefined;
    var out_buf: [span.max_bytes]u8 = undefined;
    const flags = ctx.inputs.maps.ifm2_broadcast;
    var c: u32 = 0;
    while (c < depth) {
        const n = span.binaryChunkLen(c, depth, ctx.cfg.ifm, ctx.cfg.ifm2, ctx.cfg.ofm, flags);
        const ok = n > 1 and span.loadBinaryChunkCfg(memory, regions, ctx.inputs, ctx.cfg, y, x, c, n, &chunk);
        if (ok) {
            shadeChunk(ctx, flags & minmax.broadcast_reverse != 0, &chunk, &out_buf);
            if (span.tryWriteChunk(memory, chunk.o_at, out_buf[0 .. n * ctx.cfg.ofm.size])) {
                c += n;
                continue;
            }
        }
        for (0..n) |i| {
            const cc = c + @as(u32, @intCast(i));
            try stepElement(memory, regions, ctx.mode, ctx.inputs, ctx.cfg, ctx.operands, ctx.zp, ctx.table, y, x, cc);
        }
        c += n;
    }
    return depth;
}

fn shadeChunk(ctx: RunCtx, reversed: bool, chunk: *const span.BinaryChunk, out_buf: *[span.max_bytes]u8) void {
    const q = ctx.inputs.quant;
    const shift: u6 = @intCast(q.ofm_scale.shift);
    for (0..chunk.count) |i| {
        const left = ctx.operands.scaled(chunk.getA(i, ctx.cfg.ifm) - ctx.zp.a, true);
        const right = ctx.operands.scaled(chunk.getB(i, ctx.cfg.ifm2) - ctx.zp.b, false);
        const raw = combineScaled(ctx.mode, reversed, left, right);
        const scaled = round.apply(raw, q.ofm_scale.scale, shift, ctx.cfg.rounding);
        span.packElement(out_buf, i, ctx.cfg.ofm, lut.finalize(scaled, ctx.zp.o, ctx.cfg.ofm, q, ctx.table));
    }
}

const vela = chip_root.periph.npu.vela;

const addsub = vela.addsub;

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

/// ADD, IFM scale 0.05 (zp -3), IFM2 0.08 (zp 4), OFM 0.11 (zp 7). The
/// scales differ, so Vela uses advanced scaling: IFM_PRECISION 0x0101
/// scales the IFM (the smaller scale) by OPA_SCALE 0x50000032 shift 12,
/// and OFM_SCALE is 0x5D1745B7 shift 50.
const vela_add_adv = [_]u32{
    0x000C4025, 0x50000032, 0x00004026, 0x00000000, 0x00324024, 0x5D1745B7,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0001010B, 0x0001010C, 0x0001010A,
    0x00030104, 0x00004006, 0x00000001, 0x00004005, 0x00000008, 0x00004004,
    0x00000004, 0xFFFD0109, 0x01010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x0001011B, 0x0001011C, 0x0001011A, 0x00010112, 0x00010111,
    0x00030113, 0x00004016, 0x00000001, 0x00004015, 0x00000008, 0x00004014,
    0x00000004, 0x00070118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x00010116, 0x00010115, 0x00070117, 0x002E010D, 0x002E012D, 0x000A018D,
    0x00000124, 0x0001018F, 0x00004080, 0x00000010, 0x00004081, 0x00000000,
    0x00004082, 0x00000000, 0x00004083, 0x00000000, 0x0001018B, 0x0001018C,
    0x0001018A, 0x00004086, 0x00000001, 0x00004085, 0x00000008, 0x00004084,
    0x00000004, 0x00040189, 0x00010185, 0x00000180, 0x0000012F, 0x00010006,
    0xFFFF0000,
};

const add_adv_a = hexBytes("e2716fced7c1d1b8524961b7e34ee23b");

const add_adv_b = hexBytes("89ebaffdb268f84a85a74b3f30e7e47d");

const add_adv_ofm = hexBytes("a12afdedba34ea1bd1e668121b17e37b");

/// SUB, IFM scale 0.08 (zp 4), IFM2 0.05 (zp -3), OFM 0.11 (zp 7). Here
/// IFM2 has the smaller scale, so IFM_PRECISION 0x0201 scales IFM2.
const vela_sub_adv = [_]u32{
    0x000C4025, 0x50000032, 0x00004026, 0x00000000, 0x00324024, 0x5D1745B7,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0001010B, 0x0001010C, 0x0001010A,
    0x00030104, 0x00004006, 0x00000001, 0x00004005, 0x00000008, 0x00004004,
    0x00000004, 0x00040109, 0x02010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x0001011B, 0x0001011C, 0x0001011A, 0x00010112, 0x00010111,
    0x00030113, 0x00004016, 0x00000001, 0x00004015, 0x00000008, 0x00004014,
    0x00000004, 0x00070118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x00010116, 0x00010115, 0x00070117, 0x002E010D, 0x002E012D, 0x000A018D,
    0x00000124, 0x0001018F, 0x00004080, 0x00000010, 0x00004081, 0x00000000,
    0x00004082, 0x00000000, 0x00004083, 0x00000000, 0x0001018B, 0x0001018C,
    0x0001018A, 0x00004086, 0x00000001, 0x00004085, 0x00000008, 0x00004084,
    0x00000004, 0xFFFD0189, 0x00010185, 0x00000180, 0x0000012F, 0x00020006,
    0xFFFF0000,
};

const sub_adv_a = hexBytes("761dc113f7054a81d80cbf7766e59b84");

const sub_adv_b = hexBytes("c5be69720b6590f9bd9daf94377b0090");

const sub_adv_ofm = hexBytes("7336a5ddf7d86baa0438f87f34b7b9db");

/// ADD, both inputs at scale 0.05 (zp 3 and -2), OFM 0.1 (zp 1). Equal
/// scales and an OFM scale with its low 12 bits clear, so Vela uses
/// simplified scaling: IFM_PRECISION 0x0001, OPA_SCALE and OPB_SCALE both
/// 0x8000 shift 0, OFM_SCALE 0x40000000 shift 46.
const vela_add_simple = [_]u32{
    0x00004025, 0x00008000, 0x00004026, 0x00008000, 0x002E4024, 0x40000000,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0001010B, 0x0001010C, 0x0001010A,
    0x00030104, 0x00004006, 0x00000001, 0x00004005, 0x00000008, 0x00004004,
    0x00000004, 0x00030109, 0x00010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x0001011B, 0x0001011C, 0x0001011A, 0x00010112, 0x00010111,
    0x00030113, 0x00004016, 0x00000001, 0x00004015, 0x00000008, 0x00004014,
    0x00000004, 0x00010118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x00010116, 0x00010115, 0x00070117, 0x002E010D, 0x002E012D, 0x000A018D,
    0x00000124, 0x0001018F, 0x00004080, 0x00000010, 0x00004081, 0x00000000,
    0x00004082, 0x00000000, 0x00004083, 0x00000000, 0x0001018B, 0x0001018C,
    0x0001018A, 0x00004086, 0x00000001, 0x00004085, 0x00000008, 0x00004084,
    0x00000004, 0xFFFE0189, 0x00010185, 0x00000180, 0x0000012F, 0x00010006,
    0xFFFF0000,
};

const add_simple_a = hexBytes("41822d384fd4046edd9aa12a4051b131");

const add_simple_b = hexBytes("3d7f4d4428ca7bcdaa199421e5aec947");

const add_simple_ofm = hexBytes("40013e3f3ccf401ec4da9b261300bd3d");

/// SUB at equal scales: both inputs 0.05 (zp 3 and -2), OFM 0.1 (zp 1),
/// simplified scaling as in the ADD above.
const vela_sub_simple = [_]u32{
    0x00004025, 0x00008000, 0x00004026, 0x00008000, 0x002E4024, 0x40000000,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0001010B, 0x0001010C, 0x0001010A,
    0x00030104, 0x00004006, 0x00000001, 0x00004005, 0x00000008, 0x00004004,
    0x00000004, 0x00030109, 0x00010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x0001011B, 0x0001011C, 0x0001011A, 0x00010112, 0x00010111,
    0x00030113, 0x00004016, 0x00000001, 0x00004015, 0x00000008, 0x00004014,
    0x00000004, 0x00010118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x00010116, 0x00010115, 0x00070117, 0x002E010D, 0x002E012D, 0x000A018D,
    0x00000124, 0x0001018F, 0x00004080, 0x00000010, 0x00004081, 0x00000000,
    0x00004082, 0x00000000, 0x00004083, 0x00000000, 0x0001018B, 0x0001018C,
    0x0001018A, 0x00004086, 0x00000001, 0x00004085, 0x00000008, 0x00004084,
    0x00000004, 0xFFFE0189, 0x00010185, 0x00000180, 0x0000012F, 0x00020006,
    0xFFFF0000,
};

const sub_simple_a = hexBytes("cfb8cd0401945a1342961df4cd2ae3a0");

const sub_simple_b = hexBytes("416d666e87f9c03653a4d1ac8144cfe2");

const sub_simple_ofm = hexBytes("c5a4b2c93ccc4cedf6f7252325f109dd");

/// SUB, IFM scale 0.02 (zp 10), IFM2 0.3 (zp -20), OFM 0.25 (zp 0): a 15x
/// scale ratio. IFM_PRECISION 0x0101 scales the IFM by OPA_SCALE
/// 0x444443FD shift 15; OFM_SCALE is 0x4CCCCD00 shift 49.
const vela_sub_adv_a = [_]u32{
    0x000F4025, 0x444443FD, 0x00004026, 0x00000000, 0x00314024, 0x4CCCCD00,
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0001010B, 0x0001010C, 0x0001010A,
    0x00030104, 0x00004006, 0x00000001, 0x00004005, 0x00000008, 0x00004004,
    0x00000004, 0x000A0109, 0x01010105, 0x00000107, 0x0001011F, 0x00004010,
    0x00000000, 0x00004011, 0x00000000, 0x00004012, 0x00000000, 0x00004013,
    0x00000000, 0x0001011B, 0x0001011C, 0x0001011A, 0x00010112, 0x00010111,
    0x00030113, 0x00004016, 0x00000001, 0x00004015, 0x00000008, 0x00004014,
    0x00000004, 0x00000118, 0x01010114, 0x00000125, 0xFF800126, 0x007F0127,
    0x00010116, 0x00010115, 0x00070117, 0x002E010D, 0x002E012D, 0x000A018D,
    0x00000124, 0x0001018F, 0x00004080, 0x00000010, 0x00004081, 0x00000000,
    0x00004082, 0x00000000, 0x00004083, 0x00000000, 0x0001018B, 0x0001018C,
    0x0001018A, 0x00004086, 0x00000001, 0x00004085, 0x00000008, 0x00004084,
    0x00000004, 0xFFEC0189, 0x00010185, 0x00000180, 0x0000012F, 0x00020006,
    0xFFFF0000,
};

const sub_adv_a_a = hexBytes("76553a5eb8b747ba16fed64002349e72");

const sub_adv_a_b = hexBytes("489130fddad6e61a838aead73194fd78");

const sub_adv_a_ofm = hexBytes("9a73b2f20f140cc27f75fe1ead6de380");

fn replay(words: []const u32, a: []const u8, b: []const u8) !Memory {
    var memory = Memory{};
    @memcpy(memory.bytes[0x800..][0..a.len], a);
    @memcpy(memory.bytes[0x810..][0..b.len], b);
    const result = try vela.run.run(&memory, &test_regions, words);
    try std.testing.expectEqual(@as(u64, 16), result.elements);
    return memory;
}

test "the IFM precision picks simplified or advanced operand scaling" {
    const s = addsub.Operands.decode(
        0x0001,
        vela.quant.Scale{ .scale = 0x8000 },
        vela.quant.Scale{ .scale = 0x8000 },
    ).?;
    try std.testing.expectEqual(@as(u32, 0x8000), s.simplified.b);
    const a = addsub.Operands.decode(
        0x0201,
        vela.quant.Scale{ .scale = 0x5000_0032, .shift = 12 },
        vela.quant.Scale{},
    ).?;
    try std.testing.expect(!a.advanced.scale_a);
    try std.testing.expectEqual(@as(u6, 32), a.advanced.shift);
}

test "operand scalings Vela never emits are not decoded" {
    try std.testing.expectEqual(
        @as(?addsub.Operands, null),
        addsub.Operands.decode(0x0301, vela.quant.Scale{ .scale = 1, .shift = 12 }, vela.quant.Scale{}),
    );
    try std.testing.expectEqual(
        @as(?addsub.Operands, null),
        addsub.Operands.decode(0x0101, vela.quant.Scale{ .scale = 1, .shift = 10 }, vela.quant.Scale{}),
    );
    try std.testing.expectEqual(
        @as(?addsub.Operands, null),
        addsub.Operands.decode(0x0001, vela.quant.Scale{ .scale = 1, .shift = 1 }, vela.quant.Scale{}),
    );
}

test "an equal-scale ADD is the sum rescaled" {
    // 0x8000 * (3 + 4) = 0x38000; scale 2^30 shift 46 is 2^-16: 3.5 rounds to 4.
    const ops = addsub.Operands{ .simplified = .{ .a = 0x8000, .b = 0x8000 } };
    try std.testing.expectEqual(
        @as(i32, 5),
        addsub.element(addsub.mode_add, ops, 3, 4, 1 << 30, 46, .double, 1, -128, 127),
    );
    try std.testing.expectEqual(
        @as(i32, 1),
        addsub.element(addsub.mode_sub, ops, 3, 3, 1 << 30, 46, .double, 1, -128, 127),
    );
}

test "a Vela-compiled advanced ADD writes TFLite Micro's output" {
    const memory = try replay(&vela_add_adv, &add_adv_a, &add_adv_b);
    try std.testing.expectEqualSlices(u8, &add_adv_ofm, memory.bytes[0x800..][0..16]);
}

test "a Vela-compiled advanced SUB scaling IFM2 writes TFLite Micro's output" {
    const memory = try replay(&vela_sub_adv, &sub_adv_a, &sub_adv_b);
    try std.testing.expectEqualSlices(u8, &sub_adv_ofm, memory.bytes[0x800..][0..16]);
}

test "a Vela-compiled equal-scale ADD writes TFLite Micro's output" {
    const memory = try replay(&vela_add_simple, &add_simple_a, &add_simple_b);
    try std.testing.expectEqualSlices(u8, &add_simple_ofm, memory.bytes[0x800..][0..16]);
}

test "a Vela-compiled equal-scale SUB writes TFLite Micro's output" {
    const memory = try replay(&vela_sub_simple, &sub_simple_a, &sub_simple_b);
    try std.testing.expectEqualSlices(u8, &sub_simple_ofm, memory.bytes[0x800..][0..16]);
}

test "a Vela-compiled advanced SUB scaling the IFM writes TFLite Micro's output" {
    const memory = try replay(&vela_sub_adv_a, &sub_adv_a_a, &sub_adv_a_b);
    try std.testing.expectEqualSlices(u8, &sub_adv_a_ofm, memory.bytes[0x800..][0..16]);
}

test "an ADD with an activation function is not modelled" {
    var memory = Memory{};
    var words = vela_add_adv;
    words[51] = 0x00010125; // ACTIVATION: 1 instead of 0
    try std.testing.expectError(error.OperatorNotModelled, vela.run.run(&memory, &test_regions, &words));
}

test "extreme i32 operands and scales saturate without i64 overflow and huge shapes hit work cap" {
    const max32 = std.math.maxInt(i32);
    const min32 = std.math.minInt(i32);
    const max_u32 = std.math.maxInt(u32);
    const simp = addsub.Operands{ .simplified = .{ .a = max_u32, .b = max_u32 } };
    try std.testing.expectEqual(
        max32,
        addsub.element(addsub.mode_add, simp, max32, max32, max_u32, 0, .double, 0, min32, max32),
    );
    try std.testing.expectEqual(
        min32,
        addsub.element(addsub.mode_add, simp, min32, min32, max_u32, 0, .natural, 0, min32, max32),
    );
    try std.testing.expectEqual(
        max32,
        addsub.element(addsub.mode_sub, simp, max32, min32, max_u32, 0, .truncate, 0, min32, max32),
    );
    try std.testing.expectEqual(
        min32,
        addsub.element(addsub.mode_sub, simp, min32, max32, max_u32, 0, .double, 0, min32, max32),
    );
    const adv = addsub.Operands{ .advanced = .{ .scale_a = true, .scale = max_u32, .shift = 0 } };
    try std.testing.expectEqual(
        max32,
        addsub.element(addsub.mode_add, adv, max32, max32, max_u32, 0, .double, 0, min32, max32),
    );
    try std.testing.expectEqual(
        min32,
        addsub.element(addsub.mode_sub, adv, min32, max32, max_u32, 0, .double, 0, min32, max32),
    );

    var memory = Memory{};
    var huge = addsub.Inputs{ .bases = .{}, .maps = .{}, .quant = .{} };
    huge.maps.ifm = .{ .precision = 0x0001 };
    huge.maps.ifm2 = .{ .precision = 0x0001 };
    huge.maps.ofm = .{ .precision = 0x0101, .depth_m1 = 0xFFFF };
    huge.maps.ofm_height_m1 = 0xFFFF;
    huge.maps.ofm_width_m1 = 0xFFFF;
    huge.quant.activation_min = 0xFF80;
    huge.quant.activation_max = 0x007F;
    try std.testing.expectError(error.OperatorNotModelled, addsub.run(&memory, &test_regions, addsub.mode_add, huge));
}
