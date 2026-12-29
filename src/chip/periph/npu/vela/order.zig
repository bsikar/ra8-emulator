//! The order Vela lays a convolution's weights out in, undone: a decoded
//! weight stream back to the OHWI volume (output channel, kernel row,
//! kernel column, input channel) the model holds.
//!
//! WHAT: the walk in Vela 3.12.0's mlw_codec `reorder` (mlw_encode.c), run
//! in the other direction. Weights go in OFM-depth blocks, then IFM-depth
//! blocks, then 8x8 sub-kernels, then micro-blocks, with zero padding
//! wherever a block runs past the volume's edge.
//! WHY: the weight stream (weights.zig) only gives the values;
//! a convolution needs to know which output, tap and input each one is for.
const std = @import("std");

const chip_root = @import("../../../root.zig");

pub const Error = error{ BadShape, ShortStream, LongStream };

/// Ceiling on uncompressed OHWI weights and padded weight-stream length (16M i16 = 32 MiB).
pub const max_volume: usize = 16 * 1024 * 1024;
pub const max_padded_weights: usize = 16 * 1024 * 1024;

/// Which way the hardware traverses the kernel, from Vela's
/// NpuBlockTraversal plus the depthwise case.
const Traversal = enum { depth_first, part_kernel_first, depthwise };

/// The weight volume and the block sizes it was encoded for. The defaults
/// are the Ethos-U55-256's micro-blocks (8 deep) and Vela's 8x8 sub-kernel
/// limit at dilation 1.
pub const Layout = struct {
    ofm_depth: u32,
    kernel_height: u32,
    kernel_width: u32,
    ifm_depth: u32,
    ofm_block_depth: u32,
    traversal: Traversal = .depth_first,
    ifm_bitdepth: u32 = 8,
    ifm_ublock_depth: u32 = 8,
    ofm_ublock_depth: u32 = 8,
    decomp_h: u32 = 8,
    decomp_w: u32 = 8,

    /// How many weights the volume holds, or null on overflow.
    pub fn checkedVolume(self: Layout) ?usize {
        const khw = std.math.mul(usize, self.kernel_height, self.kernel_width) catch return null;
        const taps = std.math.mul(usize, khw, self.ifm_depth) catch return null;
        return std.math.mul(usize, taps, self.ofm_depth) catch return null;
    }

    /// How many weights the volume holds.
    pub fn volume(self: Layout) usize {
        return self.checkedVolume().?;
    }

    fn valid(self: Layout) bool {
        const vol = self.checkedVolume() orelse return false;
        return vol > 0 and vol <= max_volume and self.ofm_block_depth > 0 and
            self.ifm_ublock_depth > 0 and self.ofm_ublock_depth > 0 and
            self.decomp_h > 0 and self.decomp_w > 0;
    }
};

fn ceilDiv(n: u32, d: u32) usize {
    return if (n == 0) 0 else (@as(usize, n - 1) / d) + 1;
}

fn tiledUblocks(total: u32, block: u32, ublock: u32) ?usize {
    const full = std.math.mul(usize, total / block, ceilDiv(block, ublock)) catch return null;
    return std.math.add(usize, full, ceilDiv(total % block, ublock)) catch return null;
}

fn alignedElements(layout: Layout, bh: u32, bw: u32) ?usize {
    const n = std.math.mul(usize, bh, bw) catch return null;
    const align_to: usize = switch (layout.traversal) {
        .depth_first => 1,
        .depthwise => 4,
        .part_kernel_first => if (layout.ifm_bitdepth == 16) 2 else 4,
    };
    const rem = n % align_to;
    return if (rem == 0) n else std.math.add(usize, n, align_to - rem) catch return null;
}

fn addKernelTiles(total: *usize, l: Layout, count_y: u32, count_x: u32, bh: u32, bw: u32) bool {
    if (count_y == 0 or count_x == 0) return true;
    const tiles = std.math.mul(usize, count_y, count_x) catch return false;
    const elems = alignedElements(l, bh, bw) orelse return false;
    const part = std.math.mul(usize, tiles, elems) catch return false;
    total.* = std.math.add(usize, total.*, part) catch return false;
    return true;
}

fn kernelElements(l: Layout) ?usize {
    const fy = l.kernel_height / l.decomp_h;
    const ry = l.kernel_height % l.decomp_h;
    const fx = l.kernel_width / l.decomp_w;
    const rx = l.kernel_width % l.decomp_w;
    var total: usize = 0;
    if (!addKernelTiles(&total, l, fy, fx, l.decomp_h, l.decomp_w)) return null;
    if (!addKernelTiles(&total, l, fy, @intFromBool(rx > 0), l.decomp_h, rx)) return null;
    if (!addKernelTiles(&total, l, @intFromBool(ry > 0), fx, ry, l.decomp_w)) return null;
    if (!addKernelTiles(&total, l, @intFromBool(ry > 0), @intFromBool(rx > 0), ry, rx)) return null;
    return total;
}

/// Place `stream`, decoded weights in Vela's order, into `ohwi`. The
/// stream must be exactly as long as the padded walk.
pub fn unpack(layout: Layout, stream: []const i16, ohwi: []i16) Error!void {
    const vol = layout.checkedVolume() orelse return error.BadShape;
    if (!layout.valid() or ohwi.len != vol) return error.BadShape;
    const expected = try paddedLength(layout);
    if (stream.len < expected) return error.ShortStream;
    if (stream.len > expected) return error.LongStream;
    var walker = Walker{ .layout = layout, .stream = stream, .ohwi = ohwi };
    try walker.walk();
    if (walker.cursor != stream.len) return error.LongStream;
}

/// How many weights the walk reads, padding included: Vela's padded_length.
pub fn paddedLength(layout: Layout) Error!usize {
    if (!layout.valid()) return error.BadShape;
    const depthwise = layout.traversal == .depthwise;
    const part_kernel = layout.traversal == .part_kernel_first;
    const ifm_block: u32 = if (part_kernel or layout.ifm_bitdepth == 16) 16 else 32;
    const ofm_ublks = tiledUblocks(
        layout.ofm_depth,
        layout.ofm_block_depth,
        layout.ofm_ublock_depth,
    ) orelse return error.BadShape;
    const ifm_ublks: usize = if (depthwise)
        1
    else if (part_kernel)
        tiledUblocks(layout.ifm_depth, ifm_block, layout.ifm_ublock_depth) orelse return error.BadShape
    else
        std.math.mul(
            usize,
            ceilDiv(layout.ifm_depth, ifm_block),
            ceilDiv(ifm_block, layout.ifm_ublock_depth),
        ) catch return error.BadShape;
    const k_elems = kernelElements(layout) orelse return error.BadShape;
    const ifm_count: u32 = if (depthwise) 1 else layout.ifm_ublock_depth;
    const ublock_len = std.math.mul(usize, layout.ofm_ublock_depth, ifm_count) catch return error.BadShape;
    const blocks = std.math.mul(usize, ofm_ublks, ifm_ublks) catch return error.BadShape;
    const elems = std.math.mul(usize, blocks, k_elems) catch return error.BadShape;
    const total = std.math.mul(usize, elems, ublock_len) catch return error.BadShape;
    if (total > max_padded_weights) return error.BadShape;
    return total;
}

/// One sub-kernel of one OFM block and one IFM block.
const Brick = struct {
    ofm_z: u32,
    ofm_depth: u32,
    ifm_z: u32,
    ifm_depth: u32,
    y: u32,
    x: u32,
    height: u32,
    width: u32,
};

const Walker = struct {
    layout: Layout,
    stream: ?[]const i16 = null,
    ohwi: []i16 = &.{},
    cursor: usize = 0,

    fn walk(self: *Walker) Error!void {
        const l = self.layout;
        const depthwise = l.traversal == .depthwise;
        const part_kernel = l.traversal == .part_kernel_first;
        const ifm_block: u32 = if (part_kernel or l.ifm_bitdepth == 16) 16 else 32;
        var ofm_z: u32 = 0;
        while (ofm_z < l.ofm_depth) : (ofm_z +|= l.ofm_block_depth) {
            var ifm_z: u32 = 0;
            while (ifm_z < (if (depthwise) 1 else l.ifm_depth)) : (ifm_z +|= ifm_block) {
                const ifm_depth = if (depthwise)
                    l.ifm_ublock_depth
                else if (part_kernel)
                    @min(ifm_block, l.ifm_depth - ifm_z)
                else
                    ifm_block;
                try self.walkKernel(ofm_z, ifm_z, ifm_depth);
            }
        }
    }

    fn walkKernel(self: *Walker, ofm_z: u32, ifm_z: u32, ifm_depth: u32) Error!void {
        const l = self.layout;
        var y: u32 = 0;
        while (y < l.kernel_height) : (y +|= l.decomp_h) {
            var x: u32 = 0;
            while (x < l.kernel_width) : (x +|= l.decomp_w) {
                try self.brick(.{
                    .ofm_z = ofm_z,
                    .ofm_depth = @min(l.ofm_block_depth, l.ofm_depth - ofm_z),
                    .ifm_z = ifm_z,
                    .ifm_depth = ifm_depth,
                    .y = y,
                    .x = x,
                    .height = @min(l.kernel_height - y, l.decomp_h),
                    .width = @min(l.kernel_width - x, l.decomp_w),
                });
            }
        }
    }

    /// Kernel elements are padded to a multiple of 4 (or 2 for 16-bit
    /// part-kernel-first) where the traversal walks them in groups.
    fn elements(self: *const Walker, b: Brick) u32 {
        const n = b.height * b.width;
        return switch (self.layout.traversal) {
            .depth_first => n,
            .depthwise => std.mem.alignForward(u32, n, 4),
            .part_kernel_first => std.mem.alignForward(u32, n, if (self.layout.ifm_bitdepth == 16) 2 else 4),
        };
    }

    fn brick(self: *Walker, b: Brick) Error!void {
        const l = self.layout;
        const part_kernel = l.traversal == .part_kernel_first;
        const outer = if (part_kernel) b.ifm_depth else 1;
        const inner = if (part_kernel) 1 else b.ifm_depth;
        const count = self.elements(b);
        var ifm_outer: u32 = 0;
        while (ifm_outer < outer) : (ifm_outer +|= l.ifm_ublock_depth) {
            var ofm_ublk: u32 = 0;
            while (ofm_ublk < b.ofm_depth) : (ofm_ublk +|= l.ofm_ublock_depth) {
                try self.brickElements(b, count, inner, ofm_ublk, ifm_outer);
            }
        }
    }

    fn brickElements(self: *Walker, b: Brick, count: u32, inner: u32, ofm_ublk: u32, ifm_outer: u32) Error!void {
        const l = self.layout;
        var element: u32 = 0;
        while (element < count) : (element += 1) {
            var ifm_inner: u32 = 0;
            while (ifm_inner < inner) : (ifm_inner +|= l.ifm_ublock_depth) {
                try self.ublock(b, element, b.ofm_z + ofm_ublk, b.ifm_z + ifm_outer + ifm_inner);
            }
        }
    }

    fn ublock(self: *Walker, b: Brick, element: u32, ofm_base: u32, ifm_base: u32) Error!void {
        const l = self.layout;
        const ifm_count: u32 = if (l.traversal == .depthwise) 1 else l.ifm_ublock_depth;
        const ublock_len = @as(usize, l.ofm_ublock_depth) * ifm_count;
        const stream = self.stream orelse {
            self.cursor += ublock_len;
            return;
        };
        if (self.cursor + ublock_len > stream.len) return error.ShortStream;
        const kx = element % b.width;
        const ky = element / b.width;
        if (ky >= b.height) {
            self.cursor += ublock_len;
            return;
        }
        const ofm_full = ofm_base <= l.ofm_depth and l.ofm_depth - ofm_base >= l.ofm_ublock_depth;
        const ifm_full = ifm_base <= l.ifm_depth and l.ifm_depth - ifm_base >= ifm_count;
        if (ofm_full and ifm_full) {
            const tap_stride = @as(usize, l.kernel_height) * l.kernel_width * l.ifm_depth;
            const tap_off = (@as(usize, b.y + ky) * l.kernel_width + (b.x + kx)) * l.ifm_depth + ifm_base;
            var cur = self.cursor;
            var dst = @as(usize, ofm_base) * tap_stride + tap_off;
            for (0..l.ofm_ublock_depth) |_| {
                @memcpy(self.ohwi[dst..][0..ifm_count], stream[cur..][0..ifm_count]);
                cur += ifm_count;
                dst += tap_stride;
            }
            self.cursor = cur;
            return;
        }
        try self.ublockEdge(b, ky, kx, ofm_base, ifm_base, ifm_count);
    }

    fn ublockEdge(
        self: *Walker,
        b: Brick,
        ky: u32,
        kx: u32,
        ofm_base: u32,
        ifm_base: u32,
        ifm_count: u32,
    ) Error!void {
        const l = self.layout;
        var o: u32 = 0;
        while (o < l.ofm_ublock_depth) : (o += 1) {
            var i: u32 = 0;
            while (i < ifm_count) : (i += 1) {
                const ofm_z = @as(u64, ofm_base) + o;
                const ifm_z = @as(u64, ifm_base) + i;
                const inside = ifm_z < l.ifm_depth and ofm_z < l.ofm_depth;
                const oz: u32 = if (inside) @intCast(ofm_z) else 0;
                const iz: u32 = if (inside) @intCast(ifm_z) else 0;
                try self.visit(inside, oz, b.y + ky, b.x + kx, iz);
            }
        }
    }

    fn visit(self: *Walker, inside: bool, ofm_z: u32, wy: u32, wx: u32, ifm_z: u32) Error!void {
        defer self.cursor += 1;
        const stream = self.stream orelse return;
        if (self.cursor >= stream.len) return error.ShortStream;
        if (!inside) return;
        const l = self.layout;
        const index = ((@as(usize, ofm_z) * l.kernel_height + wy) * l.kernel_width + wx) * l.ifm_depth + ifm_z;
        self.ohwi[index] = stream[self.cursor];
    }
};

const npu_vela = chip_root.periph.npu.vela;

const order = npu_vela.order;

/// The test volume: each weight a function of its OHWI position.
fn pattern(o: usize, y: usize, x: usize, i: usize) i16 {
    return @as(i16, @intCast((o * 7 + y * 5 + x * 3 + i) % 19)) - 9;
}

fn expectKernel(layout: order.Layout, o: usize, got: []const i16, n: *usize) !void {
    for (0..layout.kernel_height) |y| {
        for (0..layout.kernel_width) |x| {
            for (0..layout.ifm_depth) |i| {
                try std.testing.expectEqual(pattern(o, y, x, i), got[n.*]);
                n.* += 1;
            }
        }
    }
}

fn expectRoundTrip(layout: order.Layout, comptime hex: []const u8, padded: usize) !void {
    const gpa = std.testing.allocator;
    var bytes: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, hex);
    const stream = try npu_vela.weights.decode(gpa, &bytes);
    defer gpa.free(stream);
    try std.testing.expectEqual(padded, stream.len);
    try std.testing.expectEqual(padded, try order.paddedLength(layout));
    const got = try gpa.alloc(i16, layout.volume());
    defer gpa.free(got);
    try order.unpack(layout, stream, got);
    var n: usize = 0;
    for (0..layout.ofm_depth) |o| {
        try expectKernel(layout, o, got, &n);
    }
}

test "depth first, one block padded out to the micro-blocks" {
    const layout = order.Layout{
        .ofm_depth = 2,
        .kernel_height = 1,
        .kernel_width = 1,
        .ifm_depth = 3,
        .ofm_block_depth = 8,
    };
    try expectRoundTrip(layout, "1800e44136e32b8301f0011d002005c0ff7fff3ffeffffffffffffffffffffff", 256);
}

test "depth first across two OFM blocks and a 3x3 kernel" {
    const layout = order.Layout{
        .ofm_depth = 10,
        .kernel_height = 3,
        .kernel_width = 3,
        .ifm_depth = 4,
        .ofm_block_depth = 8,
    };
    try expectRoundTrip(layout, "e8006c11071b43668819553a44baf296a5c29368d50f1f3a90d79101f84864d2" ++
        "e8a313787880879d5cfeffffffffffff" ++
        "ffffffffffffffffffffffffffffffffff1f603781e5a200c1910180896672e801800008a0bd5c7420000880a9090c00" ++
        "2000bad43ff33a32f62e0801fccb405253c60f0001800220d04500021810c023c3039b6826879e0008e01fdacb450708" ++
        "e0ff018000a41a0023000250510090d7918144440880fc268dbea60ca000a18bff02f08f269ac9a103000c0878240000" ++
        "02200070682f171d20000265ef1f020220f08f904b0fecf80fa04b008c000800749181a426081480ba001204c0807af4" ++
        "0fc868a2991c0002f8470fede5a23f00020020005a2a80088000685dc0e103791d19004084f84fb4c840528000fe7f00" ++
        "08d505400004c0a0170060ca68a299200002e01c7a68af010220d067ff022080ff3edac9a5ff0020f074008220000200" ++
        "c0de450602022090bdf891054000ffa9d9037bc1e0ffc03af80302e07f2293dacb01ffff807df62f500005fea3682797" ++
        "f7ff039cc03f08e0ffff4089f08100f8efc83039f400feff03fe8910c0ffff4f150103e21f268d9e8b0002f8ff7fc02f" ++
        "4053ff9700f83f10194db4ff007f0220f08fff3f40fe032080ffff0ffeffffff", 4608);
}

test "depthwise pads each kernel to a multiple of four taps" {
    const layout = order.Layout{
        .ofm_depth = 3,
        .kernel_height = 3,
        .kernel_width = 3,
        .ifm_depth = 1,
        .ofm_block_depth = 8,
        .traversal = .depthwise,
    };
    try expectRoundTrip(
        layout,
        "c800480137236c091d3284746c29536c191f2faefdf89ae06966858f720cfce36b523c00f8d803340080088003f7ffff",
        96,
    );
}

test "part kernel first walks the taps inside each micro-block" {
    const layout = order.Layout{
        .ofm_depth = 3,
        .kernel_height = 3,
        .kernel_width = 3,
        .ifm_depth = 5,
        .ofm_block_depth = 8,
        .traversal = .part_kernel_first,
    };
    try expectRoundTrip(layout, "f1036c1117551913bec65642c710211d648310d43df80f20fc68771050ffbf78" ++
        "44dd5d20084436f84308e1f9ff414198" ++
        "da17844348e147a256c1cf68e8ff2784875910c2cf6e040f2ef7ff19107ea848c1479421786ec8ff23087fd005207c6a" ++
        "41183e1114f2ff7f772908eb1fd2501050fc3fb50529fc08f13fbd8c2030f0bf76370511219c03ff0740103577090010" ++
        "c200002b00fefde3ff63ffffffffffff", 768);
}

test "a kernel taller than eight rows splits into sub-kernels" {
    const layout = order.Layout{
        .ofm_depth = 4,
        .kernel_height = 9,
        .kernel_width = 1,
        .ifm_depth = 2,
        .ofm_block_depth = 16,
    };
    try expectRoundTrip(layout, "23026c11376584cfb595d031850ca604cf0310f0fc3f0144e334b4008661fc43" ++
        "74ba40cbff03bc61fc1bc6ff3f400cff" ++
        "0bc3308cffd74f17d1ff7f80370c3cff4718c67f7d3110ddfd03fe1b3e8cffff031ee7471886ff0331e88e0efeff013e" ++
        "20e23fc330fe033addf13fc06f18c6bff1ff036efcdf30feff03fcffffffffff", 2304);
}

test "a stream of the wrong length is refused" {
    const layout = order.Layout{
        .ofm_depth = 1,
        .kernel_height = 1,
        .kernel_width = 1,
        .ifm_depth = 1,
        .ofm_block_depth = 8,
    };
    var out: [1]i16 = undefined;
    const padded = try order.paddedLength(layout);
    const zeros = @as([300]i16, @splat(0));
    try std.testing.expectError(error.ShortStream, order.unpack(layout, zeros[0 .. padded - 1], &out));
    try std.testing.expectError(error.LongStream, order.unpack(layout, zeros[0 .. padded + 1], &out));
    try order.unpack(layout, zeros[0..padded], &out);
}

test "a volume buffer of the wrong size or an empty shape is refused" {
    const layout = order.Layout{
        .ofm_depth = 1,
        .kernel_height = 1,
        .kernel_width = 1,
        .ifm_depth = 2,
        .ofm_block_depth = 8,
    };
    var out: [1]i16 = undefined;
    try std.testing.expectError(error.BadShape, order.unpack(layout, &.{}, &out));
    var empty = layout;
    empty.ofm_depth = 0;
    try std.testing.expectError(error.BadShape, order.paddedLength(empty));
}

test "overflowing and over-cap layouts are refused cleanly without panicking" {
    const max_u16_dims = order.Layout{
        .ofm_depth = 65536,
        .kernel_height = 65536,
        .kernel_width = 65536,
        .ifm_depth = 65536,
        .ofm_block_depth = 8,
    };
    try std.testing.expectEqual(@as(?usize, null), max_u16_dims.checkedVolume());
    try std.testing.expectError(error.BadShape, order.paddedLength(max_u16_dims));
    try std.testing.expectError(error.BadShape, order.unpack(max_u16_dims, &.{}, &.{}));

    const max_u32_dims = order.Layout{
        .ofm_depth = std.math.maxInt(u32),
        .kernel_height = std.math.maxInt(u32),
        .kernel_width = 1,
        .ifm_depth = 1,
        .ofm_block_depth = 8,
    };
    try std.testing.expectError(error.BadShape, order.paddedLength(max_u32_dims));

    const over_cap = order.Layout{
        .ofm_depth = 1024,
        .kernel_height = 256,
        .kernel_width = 256,
        .ifm_depth = 1,
        .ofm_block_depth = 8,
    };
    try std.testing.expectError(error.BadShape, order.paddedLength(over_cap));

    const huge_ublock = order.Layout{
        .ofm_depth = 1,
        .kernel_height = 1,
        .kernel_width = 1,
        .ifm_depth = 1,
        .ofm_block_depth = 8,
        .ofm_ublock_depth = 5000,
        .ifm_ublock_depth = 5000,
    };
    try std.testing.expectError(error.BadShape, order.paddedLength(huge_ublock));
}
