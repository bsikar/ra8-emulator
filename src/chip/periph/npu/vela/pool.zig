//! NPU_OP_POOL in MAX mode (pooling_mode 0): the largest IFM element in
//! each kernel window, clamped to ACTIVATION_MIN/MAX, written to the OFM.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const fm = @import("fm.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const quant = @import("quant.zig");
const regs = @import("regs.zig");
const span = @import("span.zig");

const chip_root = @import("../../../root.zig");

pub const mode_max: u16 = 0;

pub const Error = minmax.Error;

/// The kernel registers, raw.
pub const State = struct {
    width_m1: u16 = 0,
    height_m1: u16 = 0,
    stride: u16 = 0,
};

pub const Outcome = enum { applied, not_modelled };

/// Apply one cmd0 register set to `state`.
pub fn apply(state: *State, code: u10, param: u16) Outcome {
    const slot: *u16 = switch (code) {
        0x120 => &state.width_m1,
        0x121 => &state.height_m1,
        0x122 => &state.stride,
        else => return .not_modelled,
    };
    slot.* = param;
    return .applied;
}

pub const Step = struct { x: u32, y: u32 };

/// The kernel's stride in elements, from KERNEL_STRIDE.
pub fn step(raw: u16) Step {
    return .{
        .x = 1 + ((raw & 1) | ((raw >> 6) & 7) << 1),
        .y = 1 + (((raw >> 1) & 1) | ((raw >> 9) & 7) << 1),
    };
}

/// The TRM's supported stride range, on both axes.
pub const max_step: u32 = 3;

/// Ceiling on OFM elements and total kernel taps evaluated per pooling op.
pub const max_elements: u64 = 16 * 1024 * 1024;
pub const max_taps: u64 = 16 * 1024 * 1024;

/// True when the OFM element count and total kernel taps stay within host bounds.
pub fn withinWorkCap(inputs: Inputs) bool {
    const shape = inputs.maps.ofmShape();
    const elements: u64 = @as(u64, shape.height) * shape.width * shape.depth;
    if (elements > max_elements) return false;
    const kh: u64 = @as(u64, inputs.kernel.height_m1) + 1;
    const kw: u64 = @as(u64, inputs.kernel.width_m1) + 1;
    return @as(u128, elements) * (kh * kw) <= max_taps;
}

/// Everything the operator reads, as the program left it.
pub const Inputs = struct {
    bases: regs.State,
    maps: fm.State,
    quant: quant.State,
    kernel: State,
};

/// The TRM's max-pool padding limits (table 4-124).
const max_pad_before: u16 = 127;
const max_pad_after: u16 = 128;

const dilation_bits: u16 = (1 << 3) | (1 << 4);

const Formats = struct {
    ifm: addr.Format,
    ofm: addr.Format,
};

fn supported(inputs: Inputs) Error!Formats {
    const maps = inputs.maps;
    const pad = maps.ifm_pad;
    if (maps.ifm_upscale != 0) return error.OperatorNotModelled;
    if (inputs.kernel.stride & dilation_bits != 0) return error.OperatorNotModelled;
    const s = step(inputs.kernel.stride);
    if (s.x > max_step or s.y > max_step) return error.OperatorNotModelled;
    if (pad.top > max_pad_before or pad.left > max_pad_before) return error.OperatorNotModelled;
    if (pad.bottom > max_pad_after or pad.right > max_pad_after) return error.OperatorNotModelled;
    if (maps.ifm.zero_point != maps.ofm.zero_point) return error.OperatorNotModelled;
    const ifm = addr.ifmFormat(maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (ifm.size > 2 or ifm.size != ofm.size or ifm.signed != ofm.signed) return error.OperatorNotModelled;
    if (!lut.supported(inputs.quant.activation, ofm) or
        !lut.validBounds(inputs.quant, ofm)) return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ofm = ofm };
}

/// The IFM's height and width, from the OFM shape, kernel, stride and
/// padding.
pub fn ifmExtent(inputs: Inputs) Step {
    const k = inputs.kernel;
    const s = step(k.stride);
    const shape = inputs.maps.ofmShape();
    const pad = inputs.maps.ifm_pad;
    return .{
        .y = ((shape.height - 1) * s.y + @as(u32, k.height_m1) + 1) -| (@as(u32, pad.top) + pad.bottom),
        .x = ((shape.width - 1) * s.x + @as(u32, k.width_m1) + 1) -| (@as(u32, pad.left) + pad.right),
    };
}

/// The largest IFM element in the window whose output is (y, x, c),
/// leaving out positions that fall in the padding.
fn window(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    f: addr.Format,
    y: u32,
    x: u32,
    c: u32,
) Error!i32 {
    const maps = inputs.maps;
    const k = inputs.kernel;
    const s = step(k.stride);
    const extent = ifmExtent(inputs);
    var best: ?i32 = null;
    for (0..@as(u32, k.height_m1) + 1) |ky| for (0..@as(u32, k.width_m1) + 1) |kx| {
        const iy = @as(i64, y * s.y) + @as(i64, @intCast(ky)) - maps.ifm_pad.top;
        const ix = @as(i64, x * s.x) + @as(i64, @intCast(kx)) - maps.ifm_pad.left;
        if (iy < 0 or ix < 0 or iy >= extent.y or ix >= extent.x) continue;
        const at = addr.address(inputs.bases.ifm, maps.ifm, inputs.quant.ifm_stride, f, @intCast(iy), @intCast(ix), c);
        const v = try minmax.load(memory, try minmax.location(regions, maps.ifm.region, at, f.size), f);
        best = if (best) |b| @max(b, v) else v;
    };
    return best orelse error.OperatorNotModelled;
}

/// Run one MAX pool over the whole OFM with no LUT table.
pub fn run(memory: anytype, regions: *const dma.Regions, mode: u16, inputs: Inputs) Error!u64 {
    const empty = lut.Table{};
    return runWithLut(memory, regions, mode, inputs, &empty);
}

/// Run one MAX pool over the whole OFM. Returns the elements written.
pub fn runWithLut(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    table: *const lut.Table,
) Error!u64 {
    if (mode != mode_max) return error.OperatorNotModelled;
    const fmts = try supported(inputs);
    if (!withinWorkCap(inputs)) return error.OperatorNotModelled;
    const maps = inputs.maps;
    const shape = maps.ofmShape();
    const extent = ifmExtent(inputs);
    var written: u64 = 0;
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            const yy: u32 = @intCast(y);
            const xx: u32 = @intCast(x);
            written += try runPixel(memory, regions, inputs, fmts, extent, table, yy, xx, shape.depth);
        }
    }
    return written;
}

fn runPixel(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    fmts: Formats,
    extent: Step,
    table: *const lut.Table,
    y: u32,
    x: u32,
    depth: u32,
) Error!u64 {
    var c: u32 = 0;
    while (c < depth) {
        const n = span.poolChunkLen(c, depth, fmts.ifm, fmts.ofm);
        if (n > 1 and tryMaxChunk(memory, regions, inputs, fmts, extent, table, y, x, c, n)) {
            c += n;
            continue;
        }
        for (0..n) |i| {
            try stepElement(memory, regions, inputs, fmts, table, y, x, c + @as(u32, @intCast(i)));
        }
        c += n;
    }
    return depth;
}

fn stepElement(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    fmts: Formats,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
) Error!void {
    const top = try window(memory, regions, inputs, fmts.ifm, y, x, c);
    const out = lut.finalize(top, 0, fmts.ofm, inputs.quant, table);
    const o_off = addr.address(inputs.bases.ofm, inputs.maps.ofm, inputs.quant.ofm_stride, fmts.ofm, y, x, c);
    const o_at = try minmax.location(regions, inputs.maps.ofm.region, o_off, fmts.ofm.size);
    try minmax.store(memory, o_at, out, fmts.ofm);
}

fn tryMaxChunk(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    fmts: Formats,
    extent: Step,
    table: *const lut.Table,
    y: u32,
    x: u32,
    c: u32,
    n: u32,
) bool {
    const maps = inputs.maps;
    const q = inputs.quant;
    const o_bytes = n * fmts.ofm.size;
    const o_off = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, fmts.ofm, y, x, c);
    const o_at = minmax.location(regions, maps.ofm.region, o_off, o_bytes) catch return false;
    var best: [span.tile_elems]i32 = undefined;
    if (!accumMaxWindow(memory, regions, inputs, fmts.ifm, extent, y, x, c, n, o_at, o_bytes, &best)) {
        return false;
    }
    var out_buf: [span.max_bytes]u8 = undefined;
    for (0..n) |i| {
        span.packElement(&out_buf, i, fmts.ofm, lut.finalize(best[i], 0, fmts.ofm, q, table));
    }
    return span.tryWriteChunk(memory, o_at, out_buf[0..o_bytes]);
}

fn accumMaxWindow(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    f: addr.Format,
    extent: Step,
    y: u32,
    x: u32,
    c: u32,
    n: u32,
    o_at: u32,
    o_bytes: u32,
    best: *[span.tile_elems]i32,
) bool {
    const k = inputs.kernel;
    const s = step(k.stride);
    const pad = inputs.maps.ifm_pad;
    var in_buf: [span.max_bytes]u8 = undefined;
    var has_any = false;
    for (0..@as(u32, k.height_m1) + 1) |ky| {
        const iy = @as(i64, y * s.y) + @as(i64, @intCast(ky)) - pad.top;
        if (iy < 0 or iy >= extent.y) continue;
        for (0..@as(u32, k.width_m1) + 1) |kx| {
            const ix = @as(i64, x * s.x) + @as(i64, @intCast(kx)) - pad.left;
            if (ix < 0 or ix >= extent.x) continue;
            const uy: u32 = @intCast(iy);
            const ux: u32 = @intCast(ix);
            if (!span.tryReadPoolTap(memory, regions, inputs, f, uy, ux, c, n, o_at, o_bytes, &in_buf)) {
                return false;
            }
            mergeMax(best, &in_buf, n, f, !has_any);
            has_any = true;
        }
    }
    return has_any;
}

fn mergeMax(best: *[span.tile_elems]i32, in_buf: *const [span.max_bytes]u8, n: u32, f: addr.Format, first: bool) void {
    if (first) {
        for (0..n) |i| {
            best[i] = span.unpackElement(in_buf, i, f);
        }
        return;
    }
    for (0..n) |i| {
        best[i] = @max(best[i], span.unpackElement(in_buf, i, f));
    }
}

const vela = chip_root.periph.npu.vela;

const pool = vela.pool;

fn hexBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    @setEvalBranchQuota(100_000);
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| @panic(@errorName(err));
    return out;
}

const Memory = struct {
    bytes: [0x200]u8 = @splat(0),
    pub fn read(self: *@This(), at: u32, out: []u8) error{Refused}!void {
        if (at + out.len > self.bytes.len) return error.Refused;
        @memcpy(out, self.bytes[at..][0..out.len]);
    }
    pub fn write(self: *@This(), at: u32, data: []const u8) error{Refused}!void {
        if (at + data.len > self.bytes.len) return error.Refused;
        @memcpy(self.bytes[at..][0..data.len], data);
    }
};

test "the kernel registers land and the others are passed back" {
    var state = pool.State{};
    try std.testing.expectEqual(pool.Outcome.applied, pool.apply(&state, 0x120, 2));
    try std.testing.expectEqual(pool.Outcome.applied, pool.apply(&state, 0x121, 1));
    try std.testing.expectEqual(pool.Outcome.applied, pool.apply(&state, 0x122, 3));
    try std.testing.expectEqual(pool.Outcome.not_modelled, pool.apply(&state, 0x125, 0));
    try std.testing.expectEqual(pool.State{ .width_m1 = 2, .height_m1 = 1, .stride = 3 }, state);
}

test "KERNEL_STRIDE decodes the low and extension bits as Vela writes them" {
    try std.testing.expectEqual(pool.Step{ .x = 1, .y = 1 }, pool.step(0));
    try std.testing.expectEqual(pool.Step{ .x = 2, .y = 2 }, pool.step(3));
    try std.testing.expectEqual(pool.Step{ .x = 3, .y = 1 }, pool.step(1 << 6));
    try std.testing.expectEqual(pool.Step{ .x = 1, .y = 3 }, pool.step(1 << 9));
    // The TRM gives the extension field three bits; 1 to 3 is supported.
    try std.testing.expectEqual(pool.Step{ .x = 5, .y = 1 }, pool.step(2 << 6));
    try std.testing.expectEqual(pool.Step{ .x = 1, .y = 5 }, pool.step(2 << 9));
    // Block traversal (b2) changes the order of work, not the step.
    try std.testing.expectEqual(pool.Step{ .x = 2, .y = 1 }, pool.step(1 | 1 << 2));
}

/// A 1x3x1 int8 IFM pooled by a 1x2 kernel at stride 1 into a 1x2x1 OFM.
fn test_inputs() pool.Inputs {
    var maps = vela.fm.State{};
    maps.ifm = .{ .width0_m1 = 2, .depth_m1 = 0, .precision = 1 };
    maps.ofm = .{ .width0_m1 = 1, .depth_m1 = 0, .precision = 1 };
    maps.ofm_width_m1 = 1;
    const stride = vela.quant.Stride{ .x = 1, .y = 3, .c = 1 };
    const q = vela.quant.State{
        .activation_min = 0xFF80,
        .activation_max = 0x007F,
        .ifm_stride = stride,
        .ofm_stride = stride,
    };
    var bases: @FieldType(pool.Inputs, "bases") = .{};
    bases.ofm = .{ 0x100, 0, 0, 0 };
    return .{ .bases = bases, .maps = maps, .quant = q, .kernel = .{ .width_m1 = 1 } };
}

test "MAX pool slides the window and clamps to the activation range" {
    var memory = Memory{};
    for ([_]i8{ -7, 4, -2 }, 0..) |v, i| {
        memory.bytes[i] = @bitCast(v);
    }
    const regions: vela.dma.Regions = @splat(0);
    try std.testing.expectEqual(@as(u64, 2), try pool.run(&memory, &regions, pool.mode_max, test_inputs()));
    try std.testing.expectEqual(@as(i8, 4), @as(i8, @bitCast(memory.bytes[0x100])));
    try std.testing.expectEqual(@as(i8, 4), @as(i8, @bitCast(memory.bytes[0x101])));
    var clamped = test_inputs();
    clamped.quant.activation_max = 2;
    _ = try pool.run(&memory, &regions, pool.mode_max, clamped);
    try std.testing.expectEqual(@as(i8, 2), @as(i8, @bitCast(memory.bytes[0x100])));
}

test "padded positions take no part in the max" {
    var memory = Memory{};
    for ([_]i8{ -7, -4, -2 }, 0..) |v, i| {
        memory.bytes[i] = @bitCast(v);
    }
    const regions: vela.dma.Regions = @splat(0);
    var padded = test_inputs();
    padded.maps.ifm_pad.left = 1; // windows (pad, -7), (-7, -4), (-4, -2)
    padded.maps.ofm.width0_m1 = 2;
    padded.maps.ofm_width_m1 = 2;
    try std.testing.expectEqual(@as(u64, 3), try pool.run(&memory, &regions, pool.mode_max, padded));
    try std.testing.expectEqual(@as(i8, -7), @as(i8, @bitCast(memory.bytes[0x100])));
    try std.testing.expectEqual(@as(i8, -4), @as(i8, @bitCast(memory.bytes[0x101])));
    try std.testing.expectEqual(@as(i8, -2), @as(i8, @bitCast(memory.bytes[0x102])));
}

test "what the model cannot vouch for is refused, not guessed" {
    var memory = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, 1, test_inputs()));
    var padded = test_inputs();
    padded.maps.ifm_pad.left = pool.max_pad_before + 1;
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, pool.mode_max, padded));
    var blank = test_inputs();
    blank.maps.ifm_pad.left = 3; // the first window lies wholly in the padding
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, pool.mode_max, blank));
    var dilated = test_inputs();
    dilated.kernel.stride = 1 << 3;
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, pool.mode_max, dilated));
    var wide = test_inputs();
    wide.kernel.stride = 2 << 6; // x stride 5, past the TRM's 3
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, pool.mode_max, wide));
    var mixed = test_inputs();
    mixed.maps.ofm.zero_point = 5;
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, pool.mode_max, mixed));
    try std.testing.expectEqual(@as(u8, 0), memory.bytes[0x100]);
}

/// Real Vela 3.12.0 streams (ethos-u55-256) for TFLite MAX_POOL_2D, int8,
/// 3x3 kernel, stride 2, SAME padding, scale 0.05 zero point -3, with the
/// 256 bytes after the 32-byte driver header as Vela emitted them. The
/// 5x5x8 IFM pads one on every side into a 3x3x8 OFM at 0xD0; the 4x4x8
/// IFM pads bottom and right only into a 2x2x8 OFM. Both IFMs sit at
/// region 1 offset 0.
const vela_pad_5x5 = [_]u32{
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0004010B, 0x0004010C, 0x0004010A,
    0x00070104, 0x00004006, 0x00000001, 0x00004005, 0x00000028, 0x00004004,
    0x00000008, 0xFFFD0109, 0x00010105, 0x00000107, 0x00010100, 0x00010101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x000000D0, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x0002011B,
    0x0002011C, 0x0002011A, 0x00020112, 0x00020111, 0x00070113, 0x00004016,
    0x00000001, 0x00004015, 0x00000018, 0x00004014, 0x00000008, 0xFFFD0118,
    0x00010114, 0x00020121, 0x00020120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x000A010D, 0x001E012D,
    0x00000124, 0x0000012F, 0x00000005, 0xFFFF0000,
};

const ifm_5x5 = hexBytes("6c123b070843344f1002ec47104b4618c8e8092b032052579e3970071276fcf8" ++
    "ea4f445ddc21588ced8ecb9eea33e98b" ++
    "d7334feb6dde90a70d9baea0cf4759acb135c333ef055f753ddfac8984fee0b3889fd37e6cdb5b3162b54c83e5797339" ++
    "71353a5102d176ef50df425f20d0c5d7fc40621c2c0749a4dde2e0660398f74ff62dda9d734d8b00a5e8851fcfcb2e93" ++
    "37bb1dae8aea6603acbe5349f8dcac1c4c3194456ca8aacf5e5303348404cf6996bf99f230fde0ab2bb5f6226d80bde5" ++
    "9ccbbb4563f1976b");

/// TFLite Micro's output; tflite-runtime agrees on every byte.
const ofm_5x5 = hexBytes("6c334f476d4b464f103970476d765f753d4f705d12765f7562334f7e7379734f" ++
    "71354f5f737976755040625f2c076675" ++
    "5e530366734df7695e531d34734d666937cb53496df1666b");

const vela_pad_4x4 = [_]u32{
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004006, 0x00000001, 0x00004005, 0x00000020, 0x00004004,
    0x00000008, 0xFFFD0109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00010103, 0x00010102, 0x0001011F, 0x00004010, 0x00000080, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x0001011B,
    0x0001011C, 0x0001011A, 0x00010112, 0x00010111, 0x00070113, 0x00004016,
    0x00000001, 0x00004015, 0x00000010, 0x00004014, 0x00000008, 0xFFFD0118,
    0x00010114, 0x00020121, 0x00020120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00010116, 0x00010115, 0x00070117, 0x000A010D, 0x001E012D,
    0x00000124, 0x0000012F, 0x00000005, 0xFFFF0000,
};

const ifm_4x4 = hexBytes("6c123b070843344f1002ec47104b4618c8e8092b032052579e3970071276fcf8" ++
    "ea4f445ddc21588ced8ecb9eea33e98b" ++
    "d7334feb6dde90a70d9baea0cf4759acb135c333ef055f753ddfac8984fee0b3889fd37e6cdb5b3162b54c83e5797339" ++
    "71353a5102d176ef50df425f20d0c5d7fc40621c2c0749a4dde2e0660398f74f");

const ofm_4x4 = hexBytes("6c4f4f7e6d4b5f756239707e6d7973577140627e6c0776756240627e6c79734f");

fn runVela(words: []const u32, ifm: []const u8, ofm_at: usize, ofm: []const u8) !void {
    var memory = Memory{};
    @memcpy(memory.bytes[0..ifm.len], ifm);
    const regions: vela.dma.Regions = @splat(0);
    const result = try vela.run.run(&memory, &regions, words);
    try std.testing.expectEqual(@as(u64, ofm.len), result.elements);
    try std.testing.expectEqualSlices(u8, ofm, memory.bytes[ofm_at..][0..ofm.len]);
}

test "a Vela SAME-padded max pool writes TFLite Micro's output" {
    try runVela(&vela_pad_5x5, &ifm_5x5, 0xD0, &ofm_5x5);
    try runVela(&vela_pad_4x4, &ifm_4x4, 0x80, &ofm_4x4);
}

test "MAX pool rejects adversarial huge OFM and kernel tap counts without hanging" {
    var memory = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    var huge_ofm = test_inputs();
    huge_ofm.maps.ofm_height_m1 = 0xFFFF;
    huge_ofm.maps.ofm_width_m1 = 0xFFFF;
    huge_ofm.maps.ofm.depth_m1 = 0xFFFF;
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, pool.mode_max, huge_ofm));

    var huge_kernel = test_inputs();
    huge_kernel.kernel.height_m1 = 0xFFFF;
    huge_kernel.kernel.width_m1 = 0xFFFF;
    try std.testing.expectError(error.OperatorNotModelled, pool.run(&memory, &regions, pool.mode_max, huge_kernel));
}
