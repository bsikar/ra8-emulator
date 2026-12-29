//! What NPU_OP_DMA_START does with the DMA0 registers: 1D linear, 2D strided,
//! or 3D planar copies from one memory region to another.
//!
//! NPU_SET_DMA0_SRC_REGION and _DST_REGION (cmd0 0x130 and 0x131) pick the
//! region in bits [7:0], flag internal memory in bit 8, and pick the stride
//! mode in bits [10:9] (0 = 1D, 1 = 2D, 2 = 3D). 2D/3D transfers copy blocks
//! of `size0` bytes separated by `skip0` bytes, with `size1` rows per plane
//! separated by `skip1` bytes.
const std = @import("std");

const regs = @import("regs.zig");

pub const set_dma0_src_region: u10 = 0x130;
pub const set_dma0_dst_region: u10 = 0x131;
pub const set_dma0_size0: u10 = 0x132;
pub const set_dma0_size1: u10 = 0x133;
pub const region_count = 8;
pub const stride_1d: u2 = 0;
pub const stride_2d: u2 = 1;
pub const stride_3d: u2 = 2;
/// Bytes moved per access, so one refusal says roughly where it stopped.
pub const chunk = 256;

/// The BASEP bus base of each region.
pub const Regions = [region_count]u64;

pub const Region = struct {
    index: u8 = 0,
    internal: bool = false,
    stride: u2 = stride_1d,

    /// Decode a SRC_REGION/DST_REGION command's 16-bit parameter.
    pub fn fromParam(param: u16) Region {
        return .{
            .index = @truncate(param),
            .internal = (param >> 8) & 1 == 1,
            .stride = @truncate(param >> 9),
        };
    }
};

pub const Error = error{
    StrideNotModelled,
    InternalNotModelled,
    RegionOutOfRange,
    AddressTooHigh,
    Refused,
};

pub fn externalRange(regions: *const Regions, index: u8, offset: u64, len: u64) Error!u32 {
    if (index >= region_count) return error.RegionOutOfRange;
    const start = regions[index] +% offset;
    const max_end: u64 = @as(u64, std.math.maxInt(u32)) + 1;
    if (start < offset or start > std.math.maxInt(u32) or len > max_end - start) {
        return error.AddressTooHigh;
    }
    return @intCast(start);
}

fn validateRegion(region: Region) Error!void {
    if (region.stride > stride_3d) return error.StrideNotModelled;
    if (region.internal) return error.InternalNotModelled;
}

fn busAddress(regions: *const Regions, region: Region, offset: u64, len: u64) Error!u32 {
    try validateRegion(region);
    return externalRange(regions, region.index, offset, len);
}

const bulk_chunk = 8192;

fn copyChunked(memory: anytype, from: u32, to: u32, start: u64, len: u64) Error!u64 {
    var buffer: [chunk]u8 = undefined;
    var done: u64 = start;
    while (done < len) {
        const step: usize = @intCast(@min(len - done, chunk));
        const at: u32 = @intCast(done);
        memory.read(from + at, buffer[0..step]) catch return error.Refused;
        memory.write(to + at, buffer[0..step]) catch return error.Refused;
        done += step;
    }
    return done;
}

fn copyLinear(memory: anytype, from: u32, to: u32, len: u64) Error!u64 {
    const dist: u32 = if (to >= from) to - from else from - to;
    if ((dist != 0 and dist < bulk_chunk) or len <= chunk) {
        return copyChunked(memory, from, to, 0, len);
    }
    var buffer: [bulk_chunk]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const step: usize = @intCast(@min(len - done, bulk_chunk));
        const at: u32 = @intCast(done);
        memory.read(from + at, buffer[0..step]) catch return copyChunked(memory, from, to, done, len);
        memory.write(to + at, buffer[0..step]) catch return copyChunked(memory, from, to, done, len);
        done += step;
    }
    return done;
}

fn strideAdvance(stride: u2, take: u64, skip0: u64, skip1: u64, end_of_plane: bool) Error!u64 {
    const gap: u64 = switch (stride) {
        stride_1d => 0,
        stride_2d => skip0,
        stride_3d => if (end_of_plane) skip1 else skip0,
        else => return error.StrideNotModelled,
    };
    return std.math.add(u64, take, gap) catch error.AddressTooHigh;
}

fn copyStrided(memory: anytype, regions: *const Regions, src: Region, dst: Region, dma: regs.Dma) Error!u64 {
    try validateRegion(src);
    try validateRegion(dst);
    if (dma.len == 0) return 0;
    const row_bytes = if (dma.size0 > 0) dma.size0 else dma.len;
    const rows_per_plane = if (dma.size1 > 0) dma.size1 else 1;
    var src_off = dma.src;
    var dst_off = dma.dst;
    var moved: u64 = 0;
    var row_in_plane: u64 = 0;
    while (moved < dma.len) {
        const take = @min(row_bytes, dma.len - moved);
        const from = try externalRange(regions, src.index, src_off, take);
        const to = try externalRange(regions, dst.index, dst_off, take);
        _ = try copyLinear(memory, from, to, take);
        moved += take;
        if (moved >= dma.len) break;
        row_in_plane += 1;
        const plane_end = row_in_plane >= rows_per_plane;
        if (plane_end) row_in_plane = 0;
        const src_step = try strideAdvance(src.stride, take, dma.skip0, dma.skip1, plane_end);
        const dst_step = try strideAdvance(dst.stride, take, dma.skip0, dma.skip1, plane_end);
        src_off = std.math.add(u64, src_off, src_step) catch return error.AddressTooHigh;
        dst_off = std.math.add(u64, dst_off, dst_step) catch return error.AddressTooHigh;
    }
    return moved;
}

/// Copy dma.len bytes from dma.src in `src` to dma.dst in `dst` using 1D, 2D,
/// or 3D stride mode. Returns the byte count moved; a refused access stops
/// with error.Refused, leaving earlier chunks in place.
pub fn copy(memory: anytype, regions: *const Regions, src: Region, dst: Region, dma: regs.Dma) Error!u64 {
    if (src.stride != stride_1d or dst.stride != stride_1d) {
        return copyStrided(memory, regions, src, dst, dma);
    }
    const from = try busAddress(regions, src, dma.src, dma.len);
    const to = try busAddress(regions, dst, dma.dst, dma.len);
    return copyLinear(memory, from, to, dma.len);
}

test "externalRange rejects huge len without u64 overflow" {
    const regions: Regions = .{ 0x2200_0000, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.AddressTooHigh, externalRange(&regions, 0, 0x100, std.math.maxInt(u64)));
    try std.testing.expectEqual(@as(u32, 0x2200_0100), try externalRange(&regions, 0, 0x100, 16));
}

test "bulk copy matches 256-byte chunk semantics on large, overlapping, and refused ranges" {
    const Mem = struct {
        bytes: [20_480]u8 = @splat(0),
        limit: usize = 20_480,
        pub fn read(self: *@This(), address: u32, into: []u8) error{Refused}!void {
            if (address + into.len > self.limit) return error.Refused;
            @memcpy(into, self.bytes[address..][0..into.len]);
        }
        pub fn write(self: *@This(), address: u32, data: []const u8) error{Refused}!void {
            if (address + data.len > self.limit) return error.Refused;
            @memcpy(self.bytes[address..][0..data.len], data);
        }
    };
    const regions: Regions = @splat(0);
    const r0 = Region.fromParam(0);
    var mem = Mem{};
    for (0..10_000) |i| {
        mem.bytes[i] = @truncate(i *% 29 +% 3);
    }
    try std.testing.expectEqual(@as(u64, 10_000), try copy(&mem, &regions, r0, r0, .{ .src = 0, .dst = 10_000, .len = 10_000 }));
    try std.testing.expectEqualSlices(u8, mem.bytes[0..10_000], mem.bytes[10_000..20_000]);

    var ov_a = Mem{};
    var ov_b = Mem{};
    for (0..1024) |i| {
        const v: u8 = @truncate(i *% 17 +% 5);
        ov_a.bytes[i] = v;
        ov_b.bytes[i] = v;
    }
    _ = try copy(&ov_a, &regions, r0, r0, .{ .src = 0, .dst = 128, .len = 768 });
    _ = try copyChunked(&ov_b, 0, 128, 0, 768);
    try std.testing.expectEqualSlices(u8, ov_a.bytes[0..1024], ov_b.bytes[0..1024]);

    var ref_mem = Mem{ .limit = 10_000 + 600 };
    for (0..1024) |i| {
        ref_mem.bytes[i] = @truncate(i +% 1);
    }
    try std.testing.expectError(error.Refused, copy(&ref_mem, &regions, r0, r0, .{ .src = 0, .dst = 10_000, .len = 1024 }));
    try std.testing.expectEqualSlices(u8, ref_mem.bytes[0..512], ref_mem.bytes[10_000..10_512]);
    try std.testing.expectEqual(@as(u8, 0), ref_mem.bytes[10_512]);
}

test "2D and 3D DMA strides gather and scatter rows and planes accurately" {
    const Mem = struct {
        bytes: [256]u8 = @splat(0),
        pub fn read(self: *@This(), address: u32, into: []u8) error{Refused}!void {
            if (address + into.len > self.bytes.len) return error.Refused;
            @memcpy(into, self.bytes[address..][0..into.len]);
        }
        pub fn write(self: *@This(), address: u32, data: []const u8) error{Refused}!void {
            if (address + data.len > self.bytes.len) return error.Refused;
            @memcpy(self.bytes[address..][0..data.len], data);
        }
    };
    const regions: Regions = @splat(0);
    var mem = Mem{};
    for (0..64) |i| {
        mem.bytes[i] = @truncate(i + 1);
    }

    const r2d = Region{ .index = 0, .stride = stride_2d };
    const r1d = Region{ .index = 0, .stride = stride_1d };
    const moved_2d = try copy(&mem, &regions, r2d, r1d, .{
        .src = 0,
        .dst = 0x80,
        .len = 12,
        .size0 = 4,
        .skip0 = 4,
    });
    try std.testing.expectEqual(@as(u64, 12), moved_2d);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 9, 10, 11, 12, 17, 18, 19, 20 }, mem.bytes[0x80..0x8C]);

    const r3d = Region{ .index = 0, .stride = stride_3d };
    const moved_3d = try copy(&mem, &regions, r1d, r3d, .{
        .src = 0x80,
        .dst = 0xA0,
        .len = 8,
        .size0 = 2,
        .size1 = 2,
        .skip0 = 2,
        .skip1 = 6,
    });
    try std.testing.expectEqual(@as(u64, 8), moved_3d);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, mem.bytes[0xA0..0xA2]);
    try std.testing.expectEqualSlices(u8, &.{ 3, 4 }, mem.bytes[0xA4..0xA6]);
    try std.testing.expectEqualSlices(u8, &.{ 9, 10 }, mem.bytes[0xAC..0xAE]);
    try std.testing.expectEqualSlices(u8, &.{ 11, 12 }, mem.bytes[0xB0..0xB2]);

    const bad = Region{ .index = 0, .stride = 3 };
    try std.testing.expectError(error.StrideNotModelled, copy(&mem, &regions, bad, r1d, .{ .len = 4 }));
}
