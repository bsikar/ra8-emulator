//! Pixel unpacking for IT8951 LD_IMG / LD_IMG_AREA data words into the host
//! grayscale plane.
const image = @import("image.zig");
const proto = @import("wire.zig");

pub fn scaleGrey(sample: u8, bpp: u5) u8 {
    return switch (bpp) {
        8 => sample,
        4 => sample * 17,
        2 => sample * 85,
        3 => ([_]u8{ 0, 36, 73, 109, 146, 182, 219, 255 })[sample & 7],
        else => blk: {
            const max_value = (@as(u32, 1) << bpp) - 1;
            break :blk @intCast((@as(u32, sample) * 255 + max_value / 2) / max_value);
        },
    };
}

/// Unpack one 16-bit data word of pixels into `panel`'s active load window.
pub fn takePixels(panel: anytype, word: u16) void {
    if (panel.load_left == 0 or panel.load_width == 0) {
        panel.overrun +%= 1;
        return;
    }
    const taken = @min(@as(u32, panel.pixels_per_word), panel.load_left);
    const bpp = proto.bitsPerPixel(panel.load_mode >> proto.wire.format_shift);
    const is_big_endian = (panel.load_mode & proto.wire.endian_mask) != 0;
    const mask = (@as(u32, 1) << bpp) - 1;
    const rot = panel.load_mode & proto.wire.rotation_mask;
    const lw: u32 = panel.load_width;
    var row: u32 = panel.loaded_pixels / lw;
    var col: u32 = panel.loaded_pixels % lw;
    if (panel.planes.ready()) {
        storeWordPixels(panel, word, taken, bpp, mask, is_big_endian, rot, &row, &col);
    } else {
        var k: u32 = 1;
        while (k < taken) : (k += 1) {
            _ = panel.planes.ready();
        }
    }
    panel.loaded_pixels += taken;
    panel.load_left -= taken;
    panel.pixels += taken;
}

fn storeWordPixels(
    panel: anytype,
    word: u16,
    taken: u32,
    bpp: u5,
    mask: u32,
    is_big_endian: bool,
    rot: u16,
    row: *u32,
    col: *u32,
) void {
    const direct = panel.planes.image.obs == null and rot == 0;
    const plane_w: u32 = panel.planes.image.width;
    const plane_h: u32 = panel.planes.image.height;
    const pixels = panel.planes.image.pixels;
    var index: u32 = 0;
    while (index < taken) : (index += 1) {
        const offset = image.pixelBitOffset(index, bpp, is_big_endian);
        const sample: u8 = @intCast((@as(u32, word) >> @intCast(offset)) & mask);
        const grey = scaleGrey(sample, bpp);
        if (direct) {
            const tx = @as(u32, panel.load_x) + col.*;
            const ty = @as(u32, panel.load_y) + row.*;
            if (tx < plane_w and ty < plane_h) {
                pixels[@as(usize, ty) * plane_w + tx] = grey;
            }
        } else {
            const target = image.rotate(rot, col.*, row.*, panel.load_width, panel.load_height);
            panel.planes.image.set(@as(u32, panel.load_x) + target.x, @as(u32, panel.load_y) + target.y, grey);
        }
        col.* += 1;
        if (col.* == panel.load_width) {
            col.* = 0;
            row.* += 1;
        }
    }
}
