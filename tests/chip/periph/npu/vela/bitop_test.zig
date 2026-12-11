//! Tests for src/chip/periph/npu/vela/bitop.zig (CLZ, SHR, SHL), reversed
//! operand SUB, 32-bit LUT activation, and 32-bit elementwise MUL.
const std = @import("std");
const ra8 = @import("ra8");
const vela = ra8.chip.periph.npu.vela;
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
    for (a_vals, 0..) |v, i| std.mem.writeInt(i32, mem.bytes[i * 4 ..][0..4], v, .little);
    for (b_vals, 0..) |v, i| std.mem.writeInt(i32, mem.bytes[0x100 + i * 4 ..][0..4], v, .little);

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
    for (shr_a, 0..) |v, i| std.mem.writeInt(i32, mem.bytes[i * 4 ..][0..4], v, .little);
    for (shr_b, 0..) |v, i| std.mem.writeInt(i32, mem.bytes[0x100 + i * 4 ..][0..4], v, .little);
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
