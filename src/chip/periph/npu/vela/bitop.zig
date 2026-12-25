//! Elementwise bitwise/shift operations: CLZ (mode 7), SHR (mode 8) and
//! SHL (mode 9) over signed 32-bit operands (Ethos-U55 TRM cmd0 0x006).
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const round = @import("round.zig");
const span = @import("span.zig");

const chip_root = @import("../../../root.zig");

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
    if (!lut.supported(inputs.quant.activation, ofm) or
        !lut.validBounds(inputs.quant, ofm)) return error.OperatorNotModelled;
    const rounding = round.Rounding.fromBits(addr.rounding(maps.ofm.precision)) orelse
        return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ifm2 = ifm2, .ofm = ofm, .rounding = rounding };
}

/// Shift `a` left by `shift`, saturating to signed 32-bit range on overflow.
fn shiftLeft(a: i32, shift: i32) i32 {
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
    for (0..shape.height) |y| {
        for (0..shape.width) |x| {
            const yy: u32 = @intCast(y);
            const xx: u32 = @intCast(x);
            written += try runPixel(memory, regions, mode, inputs, cfg, ofm_zp, table, yy, xx, shape.depth);
        }
    }
    return written;
}

fn runPixel(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    cfg: Config,
    ofm_zp: i32,
    table: *const lut.Table,
    y: u32,
    x: u32,
    depth: u32,
) Error!u64 {
    var chunk: span.BinaryChunk = undefined;
    var out_buf: [span.max_bytes]u8 = undefined;
    const flags = if (mode == mode_clz) @as(u16, 1 << 7) else inputs.maps.ifm2_broadcast;
    var c: u32 = 0;
    while (c < depth) {
        const n = span.binaryChunkLen(c, depth, cfg.ifm, cfg.ifm2, cfg.ofm, flags);
        const ok = n > 1 and loadBitopChunk(memory, regions, mode, inputs, cfg, y, x, c, n, &chunk);
        if (ok) {
            const rev = inputs.maps.ifm2_broadcast & reverse_operands != 0;
            shadeBitopChunk(mode, rev, cfg, inputs.quant, ofm_zp, table, &chunk, &out_buf);
            if (span.tryWriteChunk(memory, chunk.o_at, out_buf[0 .. n * cfg.ofm.size])) {
                c += n;
                continue;
            }
        }
        for (0..n) |i| {
            try evalOne(memory, regions, mode, inputs, cfg, ofm_zp, table, y, x, c + @as(u32, @intCast(i)));
        }
        c += n;
    }
    return depth;
}

fn loadBitopChunk(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    cfg: Config,
    y: u32,
    x: u32,
    c: u32,
    n: u32,
    chunk: *span.BinaryChunk,
) bool {
    if (mode != mode_clz) {
        return span.loadBinaryChunk(memory, regions, inputs, cfg.ifm, cfg.ifm2, cfg.ofm, y, x, c, n, chunk);
    }
    const maps = inputs.maps;
    const q = inputs.quant;
    const o_off = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, cfg.ofm, y, x, c);
    const o_at = minmax.location(regions, maps.ofm.region, o_off, n * cfg.ofm.size) catch return false;
    const a_off = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, cfg.ifm, y, x, c);
    const a_at = minmax.location(regions, maps.ifm.region, a_off, n * cfg.ifm.size) catch return false;
    if (!span.elementwiseAliasSafe(o_at, cfg.ofm.size, a_at, cfg.ifm.size, n)) return false;
    memory.read(a_at, chunk.a_buf[0 .. n * cfg.ifm.size]) catch return false;
    chunk.count = n;
    chunk.o_at = o_at;
    return true;
}

fn shadeBitopChunk(
    mode: u16,
    reversed: bool,
    cfg: Config,
    q: anytype,
    ofm_zp: i32,
    table: *const lut.Table,
    chunk: *const span.BinaryChunk,
    out_buf: *[span.max_bytes]u8,
) void {
    for (0..chunk.count) |i| {
        const a = chunk.getA(i, cfg.ifm);
        const raw: i128 = if (mode == mode_clz)
            @intCast(@clz(@as(u32, @bitCast(a))))
        else blk: {
            const b = chunk.getB(i, cfg.ifm2);
            const left = if (reversed) b else a;
            const right = if (reversed) a else b;
            break :blk if (mode == mode_shr) round.shiftRight(left, right, cfg.rounding) else shiftLeft(left, right);
        };
        span.packElement(out_buf, i, cfg.ofm, lut.finalize(raw, ofm_zp, cfg.ofm, q, table));
    }
}

const vela = chip_root.periph.npu.vela;

const bitop = vela.bitop;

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

test "CLZ, SHL, and SHR cover 32-bit shifts, HalfUp rounding, and int8 narrow" {
    var mem = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    const table = vela.lut.Table{};
    const a_vals = [_]i32{ 0, 1, 1 << 19, -1 };
    const b_vals = [_]i32{ 0, 12, 34, 1 };
    for (a_vals, 0..) |v, i| {
        std.mem.writeInt(i32, mem.bytes[i * 4 ..][0..4], v, .little);
    }
    for (b_vals, 0..) |v, i| {
        std.mem.writeInt(i32, mem.bytes[0x100 + i * 4 ..][0..4], v, .little);
    }

    var inputs = bitop.Inputs{
        .bases = .{ .ifm = .{ 0, 0, 0, 0 }, .ifm2 = .{ 0x100, 0, 0, 0 }, .ofm = .{ 0x200, 0, 0, 0 } },
        .maps = .{
            .ifm = .{ .width0_m1 = 3, .depth_m1 = 0, .precision = 0x09 },
            .ifm2 = .{ .width0_m1 = 3, .depth_m1 = 0, .precision = 0x09 },
            .ofm = .{ .width0_m1 = 3, .depth_m1 = 0, .precision = 0x05 },
            .ofm_width_m1 = 3,
        },
        .quant = .{
            .ifm_stride = .{ .x = 4, .y = 16, .c = 4 },
            .ifm2_stride = .{ .x = 4, .y = 16, .c = 4 },
            .ofm_stride = .{ .x = 4, .y = 16, .c = 4 },
        },
    };
    _ = try bitop.run(&mem, &regions, bitop.mode_clz, inputs, &table);
    try std.testing.expectEqual(@as(i32, 32), std.mem.readInt(i32, mem.bytes[0x200..0x204], .little));
    try std.testing.expectEqual(@as(i32, 31), std.mem.readInt(i32, mem.bytes[0x204..0x208], .little));
    try std.testing.expectEqual(@as(i32, 12), std.mem.readInt(i32, mem.bytes[0x208..0x20C], .little));
    try std.testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, mem.bytes[0x20C..0x210], .little));

    // SHL saturates on overflow (1 << 34 -> maxInt(i32)) and shifts normally for small shifts.
    _ = try bitop.run(&mem, &regions, bitop.mode_shl, inputs, &table);
    try std.testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, mem.bytes[0x200..0x204], .little));
    try std.testing.expectEqual(@as(i32, 4096), std.mem.readInt(i32, mem.bytes[0x204..0x208], .little));
    try std.testing.expectEqual(std.math.maxInt(i32), std.mem.readInt(i32, mem.bytes[0x208..0x20C], .little));
    try std.testing.expectEqual(@as(i32, -2), std.mem.readInt(i32, mem.bytes[0x20C..0x210], .little));

    // SHR with HalfUp (NATURAL) rounding into int8 with ofm_zero_point = -128 (Softmax PASS 30).
    const shr_a = [_]i32{ 1 << 30, 1 << 29, 0, (1 << 30) - 1 };
    const shr_b = [_]i32{ 23, 23, 34, 22 };
    for (shr_a, 0..) |v, i| {
        std.mem.writeInt(i32, mem.bytes[i * 4 ..][0..4], v, .little);
    }
    for (shr_b, 0..) |v, i| {
        std.mem.writeInt(i32, mem.bytes[0x100 + i * 4 ..][0..4], v, .little);
    }
    inputs.maps.ofm.precision = 0x8001;
    inputs.maps.ofm.zero_point = 0xFF80;
    inputs.quant.activation_min = 0xFF80;
    inputs.quant.activation_max = 0x007F;
    inputs.quant.ofm_stride = .{ .x = 1, .y = 4, .c = 1 };
    _ = try bitop.run(&mem, &regions, bitop.mode_shr, inputs, &table);
    try std.testing.expectEqual(@as(i8, 0), @as(i8, @bitCast(mem.bytes[0x200]))); // 128 - 128
    try std.testing.expectEqual(@as(i8, -64), @as(i8, @bitCast(mem.bytes[0x201]))); // 64 - 128
    try std.testing.expectEqual(@as(i8, -128), @as(i8, @bitCast(mem.bytes[0x202]))); // 0 - 128
    try std.testing.expectEqual(@as(i8, 127), @as(i8, @bitCast(mem.bytes[0x203]))); // 256 - 128 clamped
}

test "reversed-operand SUB and 32-bit MUL match Ethos-U55 Softmax arithmetic" {
    var mem = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    const table = vela.lut.Table{};
    std.mem.writeInt(i32, mem.bytes[0..4], 12, .little);
    std.mem.writeInt(i32, mem.bytes[0x100..0x104], 35, .little);
    var inputs = vela.addsub.Inputs{
        .bases = .{ .ifm = .{ 0, 0, 0, 0 }, .ifm2 = .{ 0x100, 0, 0, 0 }, .ofm = .{ 0x200, 0, 0, 0 } },
        .maps = .{
            .ifm = .{ .depth_m1 = 0, .precision = 0x09 },
            .ifm2 = .{ .depth_m1 = 0, .precision = 0x09 },
            .ofm = .{ .depth_m1 = 0, .precision = 0x0105 },
            .ifm2_broadcast = 0x47,
        },
        .quant = .{
            .ofm_scale = .{ .scale = 1, .shift = 0 },
            .opa_scale = .{ .scale = 1, .shift = 0 },
            .opb_scale = .{ .scale = 1, .shift = 0 },
            .ifm_stride = .{ .x = 4, .y = 4, .c = 4 },
            .ifm2_stride = .{ .x = 4, .y = 4, .c = 4 },
            .ofm_stride = .{ .x = 4, .y = 4, .c = 4 },
        },
    };
    _ = try vela.addsub.runWithLut(&mem, &regions, vela.addsub.mode_sub, inputs, &table);
    // Reversed SUB computes ifm2 - ifm = 35 - 12 = 23.
    try std.testing.expectEqual(@as(i32, 23), std.mem.readInt(i32, mem.bytes[0x200..0x204], .little));

    // 32-bit MUL with shift=31 (Q0.31 * Q2.29 -> Q2.29): (1<<30) * (-1010580540) / 2^31 = -505290270.
    std.mem.writeInt(i32, mem.bytes[0..4], 1 << 30, .little);
    std.mem.writeInt(i32, mem.bytes[0x100..0x104], -1010580540, .little);
    inputs.maps.ifm2_broadcast = 0;
    inputs.quant.ofm_scale = .{ .scale = 1 << 30, .shift = 31 };
    _ = try vela.mul.runWithLut(&mem, &regions, inputs, &table);
    try std.testing.expectEqual(@as(i32, -505290270), std.mem.readInt(i32, mem.bytes[0x200..0x204], .little));

    // 32-bit MUL with shift=0 performs exact 32-bit multiplication.
    std.mem.writeInt(i32, mem.bytes[0..4], 12345, .little);
    std.mem.writeInt(i32, mem.bytes[0x100..0x104], 4, .little);
    inputs.quant.ofm_scale = .{ .scale = 1, .shift = 0 };
    _ = try vela.mul.runWithLut(&mem, &regions, inputs, &table);
    try std.testing.expectEqual(@as(i32, 49380), std.mem.readInt(i32, mem.bytes[0x200..0x204], .little));
}
