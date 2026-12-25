//! Contiguous channel-span bulk I/O helpers for Vela NPU elementwise and
//! pooling operators. Respects both NHWC (full-depth contiguous) and NHCWB16
//! (16-channel brick contiguous) addressing, checks shifted-overlap safety
//! against destination writes, and returns null on any error/overlap so the
//! caller cleanly falls back to the exact per-element path.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const minmax = @import("minmax.zig");

/// Maximum elements processed per stack tile (64 * 4 = 256 bytes max).
pub const tile_elems: usize = 64;
pub const max_bytes: usize = tile_elems * 4;

const broadcast_h: u16 = 1 << 0;
const broadcast_w: u16 = 1 << 1;
const broadcast_c: u16 = 1 << 2;
const broadcast_scalar: u16 = 1 << 7;

/// Contiguous element count along channel axis starting at `c` for `layout`.
pub inline fn contiguous(c: u32, depth: u32, layout: addr.Layout) u32 {
    const rem = depth - c;
    if (layout == .nhwc) return rem;
    return @min(rem, addr.brick - (c % addr.brick));
}

/// True when byte ranges `[a0, a0 + a_len)` and `[b0, b0 + b_len)` intersect.
pub inline fn rangesOverlap(a0: u32, a_len: u32, b0: u32, b_len: u32) bool {
    return @as(u64, a0) < @as(u64, b0) + b_len and @as(u64, b0) < @as(u64, a0) + a_len;
}

/// Safe for bulk read-compute-write when disjoint OR exact same-size in-place.
pub inline fn elementwiseAliasSafe(o_at: u32, o_size: u32, src_at: u32, src_size: u32, count: u32) bool {
    if (o_at == src_at and o_size == src_size) return true;
    return !rangesOverlap(o_at, count * o_size, src_at, count * src_size);
}

/// Unpack element `index` from a little-endian raw byte buffer.
pub inline fn unpackElement(buf: []const u8, index: usize, f: addr.Format) i32 {
    if (f.size == 1) {
        const b = buf[index];
        return if (f.signed) @as(i8, @bitCast(b)) else b;
    }
    if (f.size == 2) {
        const raw = std.mem.readInt(u16, buf[index * 2 ..][0..2], .little);
        return if (f.signed) @as(i16, @bitCast(raw)) else raw;
    }
    return std.mem.readInt(i32, buf[index * 4 ..][0..4], .little);
}

/// Pack element `index` into a little-endian raw byte buffer.
pub inline fn packElement(buf: []u8, index: usize, f: addr.Format, value: i32) void {
    if (f.size == 1) {
        buf[index] = @truncate(@as(u32, @bitCast(value)));
        return;
    }
    if (f.size == 2) {
        std.mem.writeInt(u16, buf[index * 2 ..][0..2], @truncate(@as(u32, @bitCast(value))), .little);
        return;
    }
    std.mem.writeInt(i32, buf[index * 4 ..][0..4], value, .little);
}

/// Contiguous element count shared across IFM, IFM2 (taking broadcasts into account), and OFM.
pub inline fn binaryChunkLen(
    c: u32,
    depth: u32,
    ifm: addr.Format,
    ifm2: addr.Format,
    ofm: addr.Format,
    broadcast_flags: u16,
) u32 {
    var n = @min(contiguous(c, depth, ifm.layout), contiguous(c, depth, ofm.layout));
    if (broadcast_flags & (broadcast_scalar | broadcast_c) == 0) {
        n = @min(n, contiguous(c, depth, ifm2.layout));
    }
    return @min(n, tile_elems);
}

/// Resolved addresses and raw bytes for one binary elementwise channel chunk.
pub const BinaryChunk = struct {
    count: u32,
    o_at: u32,
    a_buf: [max_bytes]u8 = undefined,
    b_buf: [max_bytes]u8 = undefined,
    b_scalar_mode: bool = false,
    b_scalar_val: i32 = 0,

    pub inline fn getA(self: *const BinaryChunk, i: usize, f: addr.Format) i32 {
        return unpackElement(&self.a_buf, i, f);
    }

    pub inline fn getB(self: *const BinaryChunk, i: usize, f: addr.Format) i32 {
        if (self.b_scalar_mode) return self.b_scalar_val;
        return unpackElement(&self.b_buf, i, f);
    }
};

/// Prepare and read one binary elementwise channel chunk, or return null to
/// fall back to exact per-element execution (on overlap or bus/address error).
pub fn loadBinaryChunk(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: minmax.Inputs,
    ifm_f: addr.Format,
    ifm2_f: addr.Format,
    ofm_f: addr.Format,
    y: u32,
    x: u32,
    c: u32,
    count: u32,
    chunk: *BinaryChunk,
) bool {
    const maps = inputs.maps;
    const q = inputs.quant;
    const o_off = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, ofm_f, y, x, c);
    const o_at = minmax.location(regions, maps.ofm.region, o_off, count * ofm_f.size) catch return false;

    const a_off = addr.address(inputs.bases.ifm, maps.ifm, q.ifm_stride, ifm_f, y, x, c);
    const a_at = minmax.location(regions, maps.ifm.region, a_off, count * ifm_f.size) catch return false;
    if (!elementwiseAliasSafe(o_at, ofm_f.size, a_at, ifm_f.size, count)) return false;

    chunk.count = count;
    chunk.o_at = o_at;
    const flags = maps.ifm2_broadcast;
    if (!loadSecondOperand(memory, regions, inputs, ifm2_f, ofm_f, flags, y, x, c, count, o_at, chunk)) {
        return false;
    }
    memory.read(a_at, chunk.a_buf[0 .. count * ifm_f.size]) catch return false;
    return true;
}

fn loadSecondOperand(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: minmax.Inputs,
    ifm2_f: addr.Format,
    ofm_f: addr.Format,
    flags: u16,
    y: u32,
    x: u32,
    c: u32,
    count: u32,
    o_at: u32,
    chunk: *BinaryChunk,
) bool {
    const maps = inputs.maps;
    if (flags & broadcast_scalar != 0) {
        chunk.b_scalar_mode = true;
        chunk.b_scalar_val = if (ifm2_f.signed) @as(i16, @bitCast(maps.ifm2_scalar)) else maps.ifm2_scalar;
        return true;
    }
    const by: u32 = if (flags & broadcast_h != 0) 0 else y;
    const bx: u32 = if (flags & broadcast_w != 0) 0 else x;
    if (flags & broadcast_c != 0) {
        const b_off = addr.address(inputs.bases.ifm2, maps.ifm2, inputs.quant.ifm2_stride, ifm2_f, by, bx, 0);
        const b_at = minmax.location(regions, maps.ifm2.region, b_off, ifm2_f.size) catch return false;
        if (rangesOverlap(o_at, count * ofm_f.size, b_at, ifm2_f.size)) return false;
        chunk.b_scalar_mode = true;
        chunk.b_scalar_val = minmax.load(memory, b_at, ifm2_f) catch return false;
        return true;
    }
    const b_off = addr.address(inputs.bases.ifm2, maps.ifm2, inputs.quant.ifm2_stride, ifm2_f, by, bx, c);
    const b_at = minmax.location(regions, maps.ifm2.region, b_off, count * ifm2_f.size) catch return false;
    if (!elementwiseAliasSafe(o_at, ofm_f.size, b_at, ifm2_f.size, count)) return false;
    chunk.b_scalar_mode = false;
    memory.read(b_at, chunk.b_buf[0 .. count * ifm2_f.size]) catch return false;
    return true;
}

/// Write a packed output channel chunk, returning false to fall back per-element.
pub inline fn tryWriteChunk(memory: anytype, o_at: u32, buf: []const u8) bool {
    memory.write(o_at, buf) catch return false;
    return true;
}

/// Contiguous element count shared between IFM and OFM for pooling ops.
pub inline fn poolChunkLen(c: u32, depth: u32, ifm: addr.Format, ofm: addr.Format) u32 {
    return @min(@min(contiguous(c, depth, ifm.layout), contiguous(c, depth, ofm.layout)), tile_elems);
}

/// Read one pooling window tap (contiguous `n` channels at `(iy, ix, c)`)
/// after validating region bounds and checking for overlap with `o_at`.
pub fn tryReadPoolTap(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: anytype,
    f: addr.Format,
    iy: u32,
    ix: u32,
    c: u32,
    n: u32,
    o_at: u32,
    o_bytes: u32,
    out: []u8,
) bool {
    const i_bytes = n * f.size;
    const i_off = addr.address(inputs.bases.ifm, inputs.maps.ifm, inputs.quant.ifm_stride, f, iy, ix, c);
    const i_at = minmax.location(regions, inputs.maps.ifm.region, i_off, i_bytes) catch return false;
    if (rangesOverlap(o_at, o_bytes, i_at, i_bytes)) return false;
    memory.read(i_at, out[0..i_bytes]) catch return false;
    return true;
}

/// Accumulate signed i8 bytes from `buf[0..n]` into `sums[0..n]`.
pub fn addSignedBytes(sums: *[tile_elems]i64, buf: *const [tile_elems]u8, n: u32) void {
    for (0..n) |i| {
        sums[i] += @as(i8, @bitCast(buf[i]));
    }
}

/// Sum an unpadded pooling window across `n` contiguous int8 channels at `(y, x, c)`.
pub fn sumUnpaddedI8Window(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: anytype,
    f: addr.Format,
    kh: u32,
    kw: u32,
    sy: u32,
    sx: u32,
    y: u32,
    x: u32,
    c: u32,
    n: u32,
    o_at: u32,
    sums: *[tile_elems]i64,
) bool {
    const nearest = inputs.maps.ifm_upscale == 1;
    var in_buf: [tile_elems]u8 = undefined;
    for (0..kh) |ky| {
        const vy = y * sy + @as(u32, @intCast(ky));
        const iy = if (nearest) vy / 2 else vy;
        for (0..kw) |kx| {
            const vx = x * sx + @as(u32, @intCast(kx));
            const ix = if (nearest) vx / 2 else vx;
            if (!tryReadPoolTap(memory, regions, inputs, f, iy, ix, c, n, o_at, n, &in_buf)) return false;
            addSignedBytes(sums, &in_buf, n);
        }
    }
    return true;
}

/// Sum a padded pooling window across `n` contiguous int8 channels, returning tap count or null on fallback.
pub fn sumPaddedI8Window(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: anytype,
    f: addr.Format,
    extent_y: u32,
    extent_x: u32,
    sy: u32,
    sx: u32,
    y: u32,
    x: u32,
    c: u32,
    n: u32,
    o_at: u32,
    sums: *[tile_elems]i64,
) ?u32 {
    const k = inputs.kernel;
    const pad = inputs.maps.ifm_pad;
    var in_buf: [tile_elems]u8 = undefined;
    var count: u32 = 0;
    for (0..@as(u32, k.height_m1) + 1) |ky| {
        const iy = @as(i64, y * sy) + @as(i64, @intCast(ky)) - pad.top;
        if (iy < 0 or iy >= extent_y) continue;
        for (0..@as(u32, k.width_m1) + 1) |kx| {
            const ix = @as(i64, x * sx) + @as(i64, @intCast(kx)) - pad.left;
            if (ix < 0 or ix >= extent_x) continue;
            if (!tryReadPoolTap(memory, regions, inputs, f, @intCast(iy), @intCast(ix), c, n, o_at, n, &in_buf)) {
                return null;
            }
            addSignedBytes(sums, &in_buf, n);
            count += 1;
        }
    }
    return count;
}

/// Convenience wrapper taking any struct with `.ifm`, `.ifm2`, `.ofm` format fields.
pub fn loadBinaryChunkCfg(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: minmax.Inputs,
    cfg: anytype,
    y: u32,
    x: u32,
    c: u32,
    count: u32,
    chunk: *BinaryChunk,
) bool {
    return loadBinaryChunk(memory, regions, inputs, cfg.ifm, cfg.ifm2, cfg.ofm, y, x, c, count, chunk);
}
