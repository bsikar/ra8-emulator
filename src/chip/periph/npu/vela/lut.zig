//! Ethos-U55 internal 2 KiB SHRAM lookup table memory and post-scale activation
//! finalization (NPU_SET_ACTIVATION cmd0 0x125, DMA0_DST_REGION 0x103).
//!
//! The hardware holds 2 KiB of LUT RAM at the top of SHRAM, addressed as eight
//! 256-byte slots (LUT0..LUT7, activation opcodes 0x10..0x17). An 8-bit LUT
//! occupies one 256-byte slot (256 x i8/u8 entries); a 32-bit LUT with
//! FORCE_INT8 clip range (activation 0x3010..0x3014) occupies four slots
//! (256 x little-endian i32 entries). Signed int8 inputs map [-128, 127] to
//! table indices [0, 255] via index = value + 128.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const quant = @import("quant.zig");
const regs = @import("regs.zig");

const chip_root = @import("../../../root.zig");

pub const size: usize = 2048;
const slot_size: usize = 256;
const lut_region_index: u8 = 3;

const clip_ofm_precision: u4 = 0;
const clip_force_int8: u4 = 3;

pub const Spec = union(enum) {
    none,
    lut: struct {
        slot: u3,
        clip_range: u4,
    },
};

/// Decode NPU_SET_ACTIVATION (cmd0 0x125). Returns null for unmodelled modes.
pub fn parse(raw: u16) ?Spec {
    if (raw == 0) return .none;
    const func: u8 = @truncate(raw);
    const clip: u4 = @truncate(raw >> 12);
    if (func >= 0x10 and func <= 0x17) {
        if (clip != clip_ofm_precision and clip != clip_force_int8) return null;
        return .{ .lut = .{ .slot = @intCast(func - 0x10), .clip_range = clip } };
    }
    return null;
}

/// Whether `spec` is valid for an output feature map with format `ofm_f`.
pub fn supported(raw: u16, ofm_f: addr.Format) bool {
    const spec = parse(raw) orelse return false;
    return switch (spec) {
        .none => true,
        .lut => |l| switch (ofm_f.size) {
            1 => l.clip_range == clip_ofm_precision,
            4 => ofm_f.signed and l.clip_range == clip_force_int8 and l.slot <= 4,
            else => false,
        },
    };
}

/// The 2 KiB internal SHRAM LUT bank.
pub const Table = struct {
    bytes: [size]u8 = @splat(0),

    /// Copy LUT bytes from an external region into internal SHRAM LUT memory.
    pub fn copyFromMemory(
        self: *Table,
        memory: anytype,
        regions: *const dma.Regions,
        src: dma.Region,
        dst: dma.Region,
        d: regs.Dma,
    ) dma.Error!u64 {
        if (src.stride != dma.stride_1d or dst.stride != dma.stride_1d) return error.StrideNotModelled;
        if (src.internal or !dst.internal or dst.index != lut_region_index) return error.InternalNotModelled;
        const from = try dma.externalRange(regions, src.index, d.src, d.len);
        const lut_off: usize = @intCast(d.dst & (size - 1));
        if (d.len > size or lut_off + d.len > size) return error.InternalNotModelled;
        const total: usize = @intCast(d.len);
        if (total > dma.chunk) {
            memory.read(from, self.bytes[lut_off..][0..total]) catch {
                return self.copyFromMemoryChunked(memory, from, lut_off, d.len);
            };
            return d.len;
        }
        return self.copyFromMemoryChunked(memory, from, lut_off, d.len);
    }

    fn copyFromMemoryChunked(self: *Table, memory: anytype, from: u32, lut_off: usize, len: u64) dma.Error!u64 {
        var done: u64 = 0;
        while (done < len) {
            const step: usize = @intCast(@min(len - done, dma.chunk));
            const at: u32 = @intCast(done);
            memory.read(from + at, self.bytes[lut_off + at ..][0..step]) catch return error.Refused;
            done += step;
        }
        return done;
    }

    fn lookup8(self: *const Table, slot: u3, value: i32, signed: bool) i32 {
        const idx: usize = if (signed)
            @intCast(std.math.clamp(value, -128, 127) + 128)
        else
            @intCast(std.math.clamp(value, 0, 255));
        const raw = self.bytes[@as(usize, slot) * slot_size + idx];
        return if (signed) @as(i8, @bitCast(raw)) else raw;
    }

    fn lookup32(self: *const Table, slot: u3, value: i32) i32 {
        const idx: usize = @intCast(std.math.clamp(value, -128, 127) + 128);
        const base = @as(usize, slot) * slot_size + idx * 4;
        return std.mem.readInt(i32, self.bytes[base..][0..4], .little);
    }
};

fn signExtend8(raw: u16) i32 {
    return @as(i8, @bitCast(@as(u8, @truncate(raw))));
}

fn signExtendFmt(raw: u16, f: addr.Format) i32 {
    if (!f.signed) return raw;
    return if (f.size == 1) signExtend8(raw) else @as(i16, @bitCast(raw));
}

fn dtypeMin(f: addr.Format) i128 {
    return switch (f.size) {
        1 => if (f.signed) std.math.minInt(i8) else 0,
        2 => if (f.signed) std.math.minInt(i16) else 0,
        4 => std.math.minInt(i32),
        else => 0,
    };
}

fn dtypeMax(f: addr.Format) i128 {
    return switch (f.size) {
        1 => if (f.signed) std.math.maxInt(i8) else std.math.maxInt(u8),
        2 => if (f.signed) std.math.maxInt(i16) else std.math.maxInt(u16),
        4 => std.math.maxInt(i32),
        else => 0,
    };
}

/// Whether ACTIVATION_MIN <= ACTIVATION_MAX for `ofm_f` and `q.activation`.
pub fn validBounds(q: quant.State, ofm_f: addr.Format) bool {
    const spec = parse(q.activation) orelse return false;
    if (ofm_f.size == 4) {
        if (spec == .none) return true;
        return @max(@as(i128, signExtend8(q.activation_min)), -128) <=
            @min(@as(i128, signExtend8(q.activation_max)), 127);
    }
    const low: i128 = @max(@as(i128, signExtendFmt(q.activation_min, ofm_f)), dtypeMin(ofm_f));
    const high: i128 = @min(@as(i128, signExtendFmt(q.activation_max, ofm_f)), dtypeMax(ofm_f));
    return low <= high;
}

/// Apply OFM zero point, activation clamping, and optional SHRAM LUT lookup.
pub fn finalize(value: i128, ofm_zp: i32, ofm_f: addr.Format, q: quant.State, table: *const Table) i32 {
    const spec = parse(q.activation) orelse unreachable;
    switch (spec) {
        .none => {
            if (ofm_f.size == 4) {
                return @intCast(std.math.clamp(value, std.math.minInt(i32), std.math.maxInt(i32)));
            }
            const shifted = value + ofm_zp;
            const low: i128 = @max(@as(i128, signExtendFmt(q.activation_min, ofm_f)), dtypeMin(ofm_f));
            const high: i128 = @max(low, @min(@as(i128, signExtendFmt(q.activation_max, ofm_f)), dtypeMax(ofm_f)));
            return @intCast(std.math.clamp(shifted, low, high));
        },
        .lut => |l| {
            const shifted = value + ofm_zp;
            if (ofm_f.size == 4) {
                const low: i128 = @max(@as(i128, signExtend8(q.activation_min)), -128);
                const high: i128 = @max(low, @min(@as(i128, signExtend8(q.activation_max)), 127));
                return table.lookup32(l.slot, @intCast(std.math.clamp(shifted, low, high)));
            }
            const low: i128 = @max(@as(i128, signExtendFmt(q.activation_min, ofm_f)), dtypeMin(ofm_f));
            const high: i128 = @max(low, @min(@as(i128, signExtendFmt(q.activation_max, ofm_f)), dtypeMax(ofm_f)));
            return table.lookup8(l.slot, @intCast(std.math.clamp(shifted, low, high)), ofm_f.signed);
        },
    }
}

const vela = chip_root.periph.npu.vela;

const test_lut = vela.lut;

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

test "LUT parse decodes none, 8-bit slots and FORCE_INT8 32-bit slots" {
    try std.testing.expectEqual(test_lut.Spec.none, test_lut.parse(0).?);
    try std.testing.expectEqual(
        test_lut.Spec{ .lut = .{ .slot = 0, .clip_range = test_lut.clip_ofm_precision } },
        test_lut.parse(0x0010).?,
    );
    try std.testing.expectEqual(
        test_lut.Spec{ .lut = .{ .slot = 7, .clip_range = test_lut.clip_ofm_precision } },
        test_lut.parse(0x0017).?,
    );
    try std.testing.expectEqual(
        test_lut.Spec{ .lut = .{ .slot = 0, .clip_range = test_lut.clip_force_int8 } },
        test_lut.parse(0x3010).?,
    );
    try std.testing.expect(test_lut.parse(0x0003) == null);
    try std.testing.expect(test_lut.parse(0x0004) == null);
    try std.testing.expect(test_lut.parse(0x0018) == null);
}

test "DMA into internal SHRAM LUT loads 8-bit and 32-bit tables and maps signed int8 indices" {
    var mem = Memory{};
    for (0..256) |i| {
        const x: i32 = @as(i32, @intCast(i)) - 128;
        mem.bytes[0x100 + i] = @bitCast(@as(i8, @intCast(if (x < 0) 0 else x)));
        std.mem.writeInt(i32, mem.bytes[0x400 + i * 4 ..][0..4], x * 1000, .little);
    }
    const regions: vela.dma.Regions = @splat(0);
    var table = test_lut.Table{};
    const moved8 = try table.copyFromMemory(
        &mem,
        &regions,
        vela.dma.Region.fromParam(0x0000),
        vela.dma.Region.fromParam(0x0103),
        .{ .src = 0x100, .dst = 0xBA00, .len = 256 },
    );
    try std.testing.expectEqual(@as(u64, 256), moved8);
    try std.testing.expectEqual(@as(i32, 0), table.lookup8(2, -128, true));
    try std.testing.expectEqual(@as(i32, 0), table.lookup8(2, -1, true));
    try std.testing.expectEqual(@as(i32, 42), table.lookup8(2, 42, true));
    try std.testing.expectEqual(@as(i32, 127), table.lookup8(2, 127, true));

    const moved32 = try table.copyFromMemory(
        &mem,
        &regions,
        vela.dma.Region.fromParam(0x0000),
        vela.dma.Region.fromParam(0x0103),
        .{ .src = 0x400, .dst = 0xB800, .len = 1024 },
    );
    try std.testing.expectEqual(@as(u64, 1024), moved32);
    try std.testing.expectEqual(@as(i32, -128000), table.lookup32(0, -128));
    try std.testing.expectEqual(@as(i32, 0), table.lookup32(0, 0));
    try std.testing.expectEqual(@as(i32, 127000), table.lookup32(0, 127));
}

test "average pool with 2x nearest upsampling and 8-bit LUT activation" {
    var mem = Memory{};
    // 2x2x1 int8 IFM at 0x000: [[10, -20], [30, 40]]
    const src = [_]i8{ 10, -20, 30, 40 };
    @memcpy(mem.bytes[0..4], std.mem.sliceAsBytes(&src));
    // LUT0: clamp negative to 0, keep positive as-is.
    var table = test_lut.Table{};
    for (0..256) |i| {
        const x: i32 = @as(i32, @intCast(i)) - 128;
        table.bytes[i] = @bitCast(@as(i8, @intCast(if (x < 0) 0 else x)));
    }
    const regions: vela.dma.Regions = @splat(0);
    var inputs = vela.pool.Inputs{
        .bases = .{ .ifm = .{ 0, 0, 0, 0 }, .ofm = .{ 0x100, 0, 0, 0 } },
        .maps = .{
            .ifm = .{ .width0_m1 = 1, .height0_m1 = 1, .height1_m1 = 1, .depth_m1 = 0, .precision = 0x01 },
            .ofm = .{ .width0_m1 = 3, .height0_m1 = 3, .height1_m1 = 3, .depth_m1 = 0, .precision = 0x8101 },
            .ifm_upscale = 1,
            .ofm_width_m1 = 3,
            .ofm_height_m1 = 3,
        },
        .quant = .{
            .activation = 0x10,
            .activation_min = 0xFF80,
            .activation_max = 0x007F,
            .ofm_scale = .{ .scale = 1, .shift = 0 },
            .ifm_stride = .{ .x = 1, .y = 2, .c = 1 },
            .ofm_stride = .{ .x = 1, .y = 4, .c = 1 },
        },
        .kernel = .{ .width_m1 = 0, .height_m1 = 0, .stride = 0 },
    };
    const written = try vela.avgpool.runWithLut(&mem, &regions, inputs, &table);
    try std.testing.expectEqual(@as(u64, 16), written);
    const expected = [_]i8{
        10, 10, 0,  0,
        10, 10, 0,  0,
        30, 30, 40, 40,
        30, 30, 40, 40,
    };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected), mem.bytes[0x100..0x110]);
    // Different IFM/OFM zero points with unpadded average pool requantize cleanly.
    inputs.maps.ifm_upscale = 0;
    inputs.maps.ofm_width_m1 = 1;
    inputs.maps.ofm_height_m1 = 1;
    inputs.maps.ifm.zero_point = 0xFFF6; // -10
    inputs.maps.ofm.zero_point = 5;
    inputs.quant.activation = 0;
    inputs.quant.ofm_stride = .{ .x = 1, .y = 2, .c = 1 };
    _ = try vela.avgpool.runWithLut(&mem, &regions, inputs, &table);
    const req_want = [_]i8{ 25, -5, 45, 55 };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&req_want), mem.bytes[0x100..0x104]);
}

test "conv with 2x zeros upsampling models transposed convolution" {
    // 2x2x1 IFM [[2, 3], [4, 5]] upsampled with zeros -> 4x4, 2x2 kernel [10, 20; 30, 40], pad top=1 left=1.
    const ifm = [_]i8{ 2, 3, 4, 5 };
    const weights = [_]i16{ 10, 20, 30, 40 };
    var rec: [vela.bias.record_size]u8 = @splat(0);
    std.mem.writeInt(u32, rec[5..9], 1 << 30, .little);
    rec[9] = 30;
    const p = vela.conv.Params{
        .ifm = .{ .height = 2, .width = 2, .depth = 1 },
        .ofm = .{ .height = 4, .width = 4, .depth = 1 },
        .kernel_height = 2,
        .kernel_width = 2,
        .pad_top = 1,
        .pad_left = 1,
        .ifm_zero_point = 0,
        .ofm_zero_point = 0,
        .upscale = .zeros,
    };
    var out: [16]i32 = undefined;
    const fmt32 = vela.addr.Format{ .signed = true, .size = 4, .layout = .nhwc };
    const table = test_lut.Table{};
    try vela.conv.runWithLut(p, &ifm, &weights, &rec, fmt32, .{}, &table, &out);
    // Row 0: ky=1 hits row 0 (even) -> weights[3]*ifm (col 0,2) and weights[2]*ifm (col 1,3)
    const expected = [_]i32{
        80,  60,  120, 90,
        40,  20,  60,  30,
        160, 120, 200, 150,
        80,  40,  100, 50,
    };
    try std.testing.expectEqualSlices(i32, &expected, &out);
}

test "validBounds rejects inverted int8 and int32-LUT activation ranges" {
    const int8_f = addr.Format{ .signed = true, .size = 1, .layout = .nhwc };
    const int32_f = addr.Format{ .signed = true, .size = 4, .layout = .nhwc };
    try std.testing.expect(!test_lut.validBounds(.{ .activation_min = 10, .activation_max = 5 }, int8_f));
    try std.testing.expect(!test_lut.validBounds(
        .{ .activation = 0x3010, .activation_min = 10, .activation_max = 5 },
        int32_f,
    ));
    try std.testing.expect(test_lut.validBounds(.{ .activation_min = 10, .activation_max = 5 }, int32_f));
}

test "copyFromMemory bulk fast path falls back to 256-byte chunks on partial refusal" {
    const PartialMem = struct {
        bytes: [1024]u8 = @splat(0),
        limit: usize = 512,
        pub fn read(self: *@This(), address: u32, into: []u8) error{Refused}!void {
            if (address + into.len > self.limit) return error.Refused;
            @memcpy(into, self.bytes[address..][0..into.len]);
        }
    };
    var mem = PartialMem{};
    for (0..512) |i| {
        mem.bytes[i] = @truncate(i +% 7);
    }
    const regions: vela.dma.Regions = @splat(0);
    var table = test_lut.Table{};
    try std.testing.expectError(error.Refused, table.copyFromMemory(
        &mem,
        &regions,
        vela.dma.Region.fromParam(0x0000),
        vela.dma.Region.fromParam(0x0103),
        .{ .src = 0, .dst = 0, .len = 1024 },
    ));
    try std.testing.expectEqualSlices(u8, mem.bytes[0..512], table.bytes[0..512]);
    try std.testing.expectEqual(@as(u8, 0), table.bytes[512]);
}
