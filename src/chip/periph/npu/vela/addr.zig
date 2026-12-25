//! Where element (y, x, c) of a feature map sits, as an offset inside the
//! map's region, and how the PRECISION registers say an element is stored.
//!
//! Follows Arm's Vela 3.12.0 (Apache-2.0) register_command_stream_util.py
//! `get_address` and register_command_stream_generator.py
//! `generate_ifm_precision` / `generate_ofm_precision`. A map is split into
//! up to four tiles: x past WIDTH0 moves to tile 1 (then tile 3 past
//! HEIGHT1), y past HEIGHT0 moves to tile 2. Channels are grouped in bricks
//! of 16.

const std = @import("std");

const fm = @import("fm.zig");
const quant = @import("quant.zig");

const chip_root = @import("../../../root.zig");

pub const Layout = enum { nhwc, nhcwb16 };

/// How one element is stored.
pub const Format = struct {
    signed: bool,
    /// Bytes per element: 1, 2 or 4.
    size: u32,
    layout: Layout,
};

pub const brick: u32 = 16;

fn sizeOf(precision: u2) ?u32 {
    return switch (precision) {
        0 => 1,
        1 => 2,
        2 => 4,
        3 => null,
    };
}

/// PRECISION bits [7:6]: 0 NHWC, 1 NHCWB16; 2 and 3 are reserved.
fn layoutOf(param: u16) ?Layout {
    return switch (@as(u2, @truncate(param >> 6))) {
        0 => .nhwc,
        1 => .nhcwb16,
        else => null,
    };
}

/// Decode IFM_PRECISION or IFM2_PRECISION: signed bit 0, size bits [3:2],
/// format bits [7:6] (Ethos-U55 TRM 102420_0200_02, cmd0 0x105 and 0x185).
pub fn ifmFormat(param: u16) ?Format {
    const size = sizeOf(@truncate(param >> 2)) orelse return null;
    return .{ .signed = param & 1 != 0, .size = size, .layout = layoutOf(param) orelse return null };
}

/// Decode OFM_PRECISION: signed bit 0, size bits [2:1], format bits [7:6].
pub fn ofmFormat(param: u16) ?Format {
    const size = sizeOf(@truncate(param >> 1)) orelse return null;
    return .{ .signed = param & 1 != 0, .size = size, .layout = layoutOf(param) orelse return null };
}

/// OFM_PRECISION bits [15:14]: 0 TFL, 1 truncate, 2 natural.
pub fn rounding(param: u16) u2 {
    return @truncate(param >> 14);
}

/// The offset of element (y, x, c) inside the map's region.
pub fn address(tiles: [4]u64, map: fm.Map, stride: quant.Stride, format: Format, y: u32, x: u32, c: u32) u64 {
    var row = y;
    var col = x;
    var tile: usize = 0;
    if (col > map.width0_m1) {
        col -= @as(u32, map.width0_m1) + 1;
        tile = 1;
        if (row > map.height1_m1) {
            row -= @as(u32, map.height1_m1) + 1;
            tile += 2;
        }
    } else if (row > map.height0_m1) {
        row -= @as(u32, map.height0_m1) + 1;
        tile += 2;
    }
    const stride_c: u64 = if (format.layout == .nhwc) brick * format.size else stride.c;
    const stride_x: u64 = if (format.layout == .nhcwb16) brick * format.size else stride.x;
    return tiles[tile] +| (@as(u64, row) *| stride.y) +| (@as(u64, col) *| stride_x) +|
        (@as(u64, c / brick) *| stride_c) +| (@as(u64, c % brick) *| format.size);
}

const vela = chip_root.periph.npu.vela;

const addr = vela.addr;

const int8_nhwc = addr.Format{ .signed = true, .size = 1, .layout = .nhwc };

test "IFM precision decodes sign, size and layout" {
    // Vela: int8 NHWC is 1; int16 NHCWB16 is 1 | 1<<2 | 1<<6.
    try std.testing.expectEqual(int8_nhwc, addr.ifmFormat(1).?);
    try std.testing.expectEqual(addr.Format{ .signed = true, .size = 2, .layout = .nhcwb16 }, addr.ifmFormat(0x45).?);
    try std.testing.expectEqual(@as(?addr.Format, null), addr.ifmFormat(3 << 2));
}

test "OFM precision keeps size in bits [2:1] and rounding in [15:14]" {
    // uint8, global scale bit 8, natural rounding.
    const param: u16 = 0 | (1 << 8) | (2 << 14);
    try std.testing.expectEqual(addr.Format{ .signed = false, .size = 1, .layout = .nhwc }, addr.ofmFormat(param).?);
    try std.testing.expectEqual(@as(u2, 2), addr.rounding(param));
    try std.testing.expectEqual(@as(u32, 4), addr.ofmFormat(2 << 1).?.size);
}

test "an NHWC int8 map in one tile walks depth, then width, then height" {
    // Shape 4x8x16: Vela's strides are c 1, x 16, y 128.
    const map = vela.fm.Map{ .width0_m1 = 7, .height0_m1 = 3, .height1_m1 = 3, .depth_m1 = 15 };
    const stride = vela.quant.Stride{ .x = 16, .y = 128, .c = 1 };
    const tiles = [4]u64{ 0x100, 0, 0, 0 };
    try std.testing.expectEqual(@as(u64, 0x100), addr.address(tiles, map, stride, int8_nhwc, 0, 0, 0));
    try std.testing.expectEqual(@as(u64, 0x100 + 5), addr.address(tiles, map, stride, int8_nhwc, 0, 0, 5));
    try std.testing.expectEqual(
        @as(u64, 0x100 + 2 * 128 + 3 * 16 + 7),
        addr.address(tiles, map, stride, int8_nhwc, 2, 3, 7),
    );
}

test "NHCWB16 steps x by one brick and channel blocks by STRIDE_C" {
    // Shape 2x4x32 int8: Vela gives stride_x 16, stride_c 64, stride_y 128.
    const format = addr.Format{ .signed = true, .size = 1, .layout = .nhcwb16 };
    const map = vela.fm.Map{ .width0_m1 = 3, .height0_m1 = 1, .height1_m1 = 1, .depth_m1 = 31 };
    const stride = vela.quant.Stride{ .x = 16, .y = 128, .c = 64 };
    const tiles = [4]u64{ 0, 0, 0, 0 };
    try std.testing.expectEqual(
        @as(u64, 1 * 128 + 2 * 16 + 1 * 64 + 3),
        addr.address(tiles, map, stride, format, 1, 2, 19),
    );
}

test "coordinates past WIDTH0 and HEIGHT0 move to the other tiles" {
    const map = vela.fm.Map{ .width0_m1 = 1, .height0_m1 = 1, .height1_m1 = 0, .depth_m1 = 0 };
    const stride = vela.quant.Stride{ .x = 1, .y = 10, .c = 1 };
    const tiles = [4]u64{ 0x000, 0x100, 0x200, 0x300 };
    try std.testing.expectEqual(@as(u64, 0x200 + 10 + 1), addr.address(tiles, map, stride, int8_nhwc, 3, 1, 0));
    try std.testing.expectEqual(@as(u64, 0x100 + 1), addr.address(tiles, map, stride, int8_nhwc, 0, 3, 0));
    try std.testing.expectEqual(@as(u64, 0x300 + 1), addr.address(tiles, map, stride, int8_nhwc, 1, 3, 0));
}

test "the reserved format values 2 and 3 in bits [7:6] are refused" {
    try std.testing.expectEqual(@as(?addr.Format, null), addr.ifmFormat(1 | (2 << 6)));
    try std.testing.expectEqual(@as(?addr.Format, null), addr.ofmFormat(1 | (3 << 6)));
    try std.testing.expectEqual(addr.Layout.nhcwb16, addr.ofmFormat(1 | (1 << 6)).?.layout);
}
