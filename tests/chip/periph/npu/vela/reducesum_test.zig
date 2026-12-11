//! Tests for src/chip/periph/npu/vela/reducesum.zig (NPU_OP_POOL mode 2).
const std = @import("std");
const ra8 = @import("ra8");
const vela = ra8.chip.periph.npu.vela;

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
    for (vals, 0..) |v, i| std.mem.writeInt(i32, mem.bytes[i * 4 ..][0..4], v, .little);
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
