//! What NPU_OP_DMA_START does with the DMA0 registers: a linear copy from
//! one memory region to another.
//!
//! The addresses a Vela program puts in DMA0_SRC/DST are offsets into a
//! region, not bus addresses. NPU_SET_DMA0_SRC_REGION and _DST_REGION (cmd0
//! 0x130 and 0x131) pick the region in their parameter's low byte, flag the
//! NPU's internal memory in bit 8 and pick the stride mode in bits [10:9];
//! the driver gives each region its bus base in the BASEP registers. Layout
//! from Arm's Vela 3.12.0 (Apache-2.0) ethos_u55_regs.py
//! (npu_set_dma0_src_region_t, STRIDE_MODE_1D = 0).
//!
//! Only the 1D stride mode and external regions are modelled; the 2D and 3D
//! modes and the internal memory are refused by name rather than copied
//! wrong. That refusal is the U55's own shape, not a gap: the Ethos-U55 TRM
//! (102420_0200_02) gives SKIP0/SKIP1 (cmd1 0x033/0x034) a 2D/3D meaning
//! but lists cmd0 0x132-0x17F, where the 2D/3D sizes would go, as
//! reserved, and Vela 3.12.0 only emits 1D DMA for the U55. `memory` is anything with read/write(address, bytes), so
//! the
//! copy holds on either engine and in tests.
const std = @import("std");

const regs = @import("regs.zig");

pub const set_dma0_src_region: u10 = 0x130;
pub const set_dma0_dst_region: u10 = 0x131;
pub const region_count = 8;
pub const stride_1d: u2 = 0;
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

fn busAddress(regions: *const Regions, region: Region, offset: u64, len: u64) Error!u32 {
    if (region.stride != stride_1d) return error.StrideNotModelled;
    if (region.internal) return error.InternalNotModelled;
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

/// Copy dma.len bytes from dma.src in `src` to dma.dst in `dst`. Returns
/// the byte count moved; a refused access stops the copy with
/// error.Refused, leaving the chunks before it in place.
pub fn copy(memory: anytype, regions: *const Regions, src: Region, dst: Region, dma: regs.Dma) Error!u64 {
    const from = try busAddress(regions, src, dma.src, dma.len);
    const to = try busAddress(regions, dst, dma.dst, dma.len);
    const dist: u32 = if (to >= from) to - from else from - to;
    if ((dist != 0 and dist < bulk_chunk) or dma.len <= chunk) {
        return copyChunked(memory, from, to, 0, dma.len);
    }
    var buffer: [bulk_chunk]u8 = undefined;
    var done: u64 = 0;
    while (done < dma.len) {
        const step: usize = @intCast(@min(dma.len - done, bulk_chunk));
        const at: u32 = @intCast(done);
        memory.read(from + at, buffer[0..step]) catch return copyChunked(memory, from, to, done, dma.len);
        memory.write(to + at, buffer[0..step]) catch return copyChunked(memory, from, to, done, dma.len);
        done += step;
    }
    return done;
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

    // Forward overlap inside bulk_chunk must match chunked semantics byte-for-byte.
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

    // Partial refusal mid-bulk must leave prior 256-byte chunks intact.
    var ref_mem = Mem{ .limit = 10_000 + 600 };
    for (0..1024) |i| {
        ref_mem.bytes[i] = @truncate(i +% 1);
    }
    try std.testing.expectError(error.Refused, copy(&ref_mem, &regions, r0, r0, .{ .src = 0, .dst = 10_000, .len = 1024 }));
    try std.testing.expectEqualSlices(u8, ref_mem.bytes[0..512], ref_mem.bytes[10_000..10_512]);
    try std.testing.expectEqual(@as(u8, 0), ref_mem.bytes[10_512]);
}
