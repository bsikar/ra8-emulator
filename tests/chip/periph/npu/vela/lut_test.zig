//! Tests for src/chip/periph/npu/vela/lut.zig and IFM upscaling (nearest and
//! zero-insertion transpose) across conv, average pooling, and elementwise ops.
const std = @import("std");
const ra8 = @import("ra8");
const vela = ra8.chip.periph.npu.vela;
const lut = vela.lut;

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
    try std.testing.expectEqual(lut.Spec.none, lut.parse(0).?);
    try std.testing.expectEqual(
        lut.Spec{ .lut = .{ .slot = 0, .clip_range = lut.clip_ofm_precision } },
        lut.parse(0x0010).?,
    );
    try std.testing.expectEqual(
        lut.Spec{ .lut = .{ .slot = 7, .clip_range = lut.clip_ofm_precision } },
        lut.parse(0x0017).?,
    );
    try std.testing.expectEqual(
        lut.Spec{ .lut = .{ .slot = 0, .clip_range = lut.clip_force_int8 } },
        lut.parse(0x3010).?,
    );
    try std.testing.expect(lut.parse(0x0003) == null);
    try std.testing.expect(lut.parse(0x0004) == null);
    try std.testing.expect(lut.parse(0x0018) == null);
}

test "DMA into internal SHRAM LUT loads 8-bit and 32-bit tables and maps signed int8 indices" {
    var mem = Memory{};
    for (0..256) |i| {
        const x: i32 = @as(i32, @intCast(i)) - 128;
        mem.bytes[0x100 + i] = @bitCast(@as(i8, @intCast(if (x < 0) 0 else x)));
        std.mem.writeInt(i32, mem.bytes[0x400 + i * 4 ..][0..4], x * 1000, .little);
    }
    const regions: vela.dma.Regions = @splat(0);
    var table = lut.Table{};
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
    var table = lut.Table{};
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
    const table = lut.Table{};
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
