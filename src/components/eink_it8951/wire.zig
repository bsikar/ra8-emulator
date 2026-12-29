//! What the host puts on the e-paper line and what the controller puts back:
//! the IT8951's preamble words, its user commands, the pixel-format decode,
//! the device-info block, and the read burst a host clocks out of it.
const std = @import("std");

/// The three words a transaction opens with (IT8951 DS 3.4, table 3-3).
pub const preamble = struct {
    pub const command: u16 = 0x6000;
    pub const write: u16 = 0x0000;
    pub const read: u16 = 0x1000;
};

/// The user commands the IT8951 accepts (IT8951 DS 4.2).
pub const Command = enum(u16) {
    sys_run = 0x0001,
    standby = 0x0002,
    sleep = 0x0003,
    reg_read = 0x0010,
    reg_write = 0x0011,
    mem_bst_rd_t = 0x0012,
    mem_bst_rd_s = 0x0013,
    mem_bst_wr = 0x0014,
    mem_bst_end = 0x0015,
    load_img = 0x0020,
    load_area = 0x0021,
    load_end = 0x0022,
    display_area = 0x0034,
    display_buf_area = 0x0037,
    vcom = 0x0039,
    device_info = 0x0302,
    _,
};

/// Where each command's arguments sit in its own data-word stream.
pub const arg = struct {
    pub const reg_address: u16 = 0;
    pub const reg_value: u16 = 1;
    pub const mem_addr_l: u16 = 0;
    pub const mem_addr_h: u16 = 1;
    pub const mem_size_l: u16 = 2;
    pub const mem_size_h: u16 = 3;
    pub const mem_first_data: u16 = 4;
    /// LD_IMG / LD_IMG_AREA arg0: endianness, pixel format and rotation.
    pub const load_mode: u16 = 0;
    pub const load_img_first_pixel: u16 = 1;
    pub const load_x: u16 = 1;
    pub const load_y: u16 = 2;
    pub const load_width: u16 = 3;
    pub const load_height: u16 = 4;
    pub const load_first_pixel: u16 = 5;
    pub const display_x: u16 = 0;
    pub const display_y: u16 = 1;
    pub const display_width: u16 = 2;
    pub const display_height: u16 = 3;
    pub const display_waveform: u16 = 4;
    pub const display_buf_addr_l: u16 = 5;
    pub const display_buf_addr_h: u16 = 6;
    pub const vcom_direction: u16 = 0;
    pub const vcom_value: u16 = 1;
};

/// The vendor LUT selectors used by the panel driver.
pub const waveform = struct {
    pub const init: u16 = 0;
    pub const du: u16 = 1;
    pub const gc16: u16 = 2;
    pub const a2_m641: u16 = 4;
    pub const a2_generic: u16 = 6;
};

pub const vcom = struct {
    pub const get: u16 = 0x0000;
    pub const set: u16 = 0x0001;
    pub const power_on_mv: u16 = 1530;
};

/// Controller-owned LUT busy status register (LUTAFSR).
pub const reg = struct {
    pub const lutafsr: u16 = 0x1224;
    pub const idle: u16 = 0;
};

/// A panel's pixel geometry, which the device-info block reports.
pub const Geometry = struct {
    width: u16 = 1072,
    height: u16 = 1448,

    pub const max_side: u16 = 4096;

    pub fn pixels(self: Geometry) usize {
        return @as(usize, self.width) * self.height;
    }

    /// "WxH", each side 1..max_side.
    pub fn parse(text: []const u8) error{BadGeometry}!Geometry {
        const split = std.mem.indexOfScalar(u8, text, 'x') orelse return error.BadGeometry;
        const width = std.fmt.parseInt(u16, text[0..split], 10) catch return error.BadGeometry;
        const height = std.fmt.parseInt(u16, text[split + 1 ..], 10) catch return error.BadGeometry;
        if (width == 0 or height == 0 or width > max_side or height > max_side) return error.BadGeometry;
        return .{ .width = width, .height = height };
    }
};

/// The default panel.
pub const panel: Geometry = .{};

/// Byte assembly and the LD_IMG_AREA mode word's format field.
pub const wire = struct {
    pub const byte_bits: u4 = 8;
    pub const byte_mask: u16 = 0xFF;
    pub const word_bits: u16 = 16;
    pub const format_shift: u4 = 4;
    pub const format_mask: u16 = 0x3;
    pub const rotation_mask: u16 = 0x3;
    pub const endian_mask: u16 = 0x0100;
    pub const idle_byte: u8 = 0x00;
    pub const burst_bytes: usize = 4;
};

/// Pixels one 16-bit data word carries, by the mode word's format field:
/// 2 bpp = 0, 3 bpp = 1, 4 bpp = 2, 8 bpp = 3.
pub fn bitsPerPixel(code: u16) u5 {
    return switch (code & wire.format_mask) {
        0 => 2,
        1 => 3,
        2 => 4,
        else => 8,
    };
}

pub fn pixelsPerWord(code: u16) u16 {
    return wire.word_bits / bitsPerPixel(code);
}

/// The forty-byte GET_DEV_INFO block, as twenty 16-bit words: panel width,
/// panel height, 32-bit image buffer address, 16-byte FW version, and 16-byte
/// LUT version.
pub const info = struct {
    pub const words: u16 = 20;
    pub const img_buf_addr: u32 = 0x0012_36E0;
    pub const fw_version = "IT8951-EMU\x00\x00\x00\x00\x00\x00";
    pub const lut_version = "M641\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

    fn packWord(text: *const [16]u8, word_index: u16) u16 {
        const at = @as(usize, word_index) * 2;
        return (@as(u16, text[at]) << 8) | text[at + 1];
    }

    pub fn word(geometry: Geometry, index: u16) u16 {
        return switch (index) {
            0 => geometry.width,
            1 => geometry.height,
            2 => @truncate(img_buf_addr),
            3 => @truncate(img_buf_addr >> 16),
            4...11 => packWord(fw_version, index - 4),
            12...19 => packWord(lut_version, index - 12),
            else => 0,
        };
    }
};

/// A read burst: the dummy word the controller clocks out first, then the
/// value.
pub const Burst = struct {
    buf: [wire.burst_bytes]u8 = @splat(0),
    len: usize = 0,
    pos: usize = 0,

    pub fn pending(self: *const Burst) bool {
        return self.pos < self.len;
    }

    pub fn next(self: *Burst) u8 {
        if (!self.pending() or self.pos >= self.buf.len) return wire.idle_byte;
        const byte = self.buf[self.pos];
        self.pos += 1;
        return byte;
    }

    pub fn stage(self: *Burst, value: u16) void {
        self.buf[0] = wire.idle_byte;
        self.buf[1] = wire.idle_byte;
        self.buf[2] = @intCast((value >> wire.byte_bits) & wire.byte_mask);
        self.buf[3] = @intCast(value & wire.byte_mask);
        self.len = self.buf.len;
        self.pos = 0;
    }
};

test "a data word carries pixels by the mode word's format field" {
    try std.testing.expectEqual(@as(u16, 8), pixelsPerWord(0));
    try std.testing.expectEqual(@as(u16, 5), pixelsPerWord(1));
    try std.testing.expectEqual(@as(u16, 4), pixelsPerWord(2));
    try std.testing.expectEqual(@as(u16, 2), pixelsPerWord(3));
}

test "the format field is two bits, so anything above them is ignored" {
    try std.testing.expectEqual(pixelsPerWord(2), pixelsPerWord(0xFE));
}

test "the device-info block reports geometry, image buffer address, FW version, and LUT version" {
    try std.testing.expectEqual(panel.width, info.word(panel, 0));
    try std.testing.expectEqual(panel.height, info.word(panel, 1));
    const addr = @as(u32, info.word(panel, 2)) | (@as(u32, info.word(panel, 3)) << 16);
    try std.testing.expectEqual(info.img_buf_addr, addr);
    try std.testing.expect(info.word(panel, 4) != 0);
    try std.testing.expect(info.word(panel, 12) != 0);
    try std.testing.expectEqual(@as(u16, 0), info.word(panel, info.words));
}

test "a staged burst is the dummy word and then the value, MSB first" {
    var burst = Burst{};
    try std.testing.expect(!burst.pending());
    burst.stage(0xBEEF);
    try std.testing.expect(burst.pending());
    try std.testing.expectEqual(@as(u8, 0), burst.next());
    try std.testing.expectEqual(@as(u8, 0), burst.next());
    try std.testing.expectEqual(@as(u8, 0xBE), burst.next());
    try std.testing.expectEqual(@as(u8, 0xEF), burst.next());
    try std.testing.expect(!burst.pending());
}

test "staging again restarts the burst" {
    var burst = Burst{};
    burst.stage(0x1234);
    _ = burst.next();
    burst.stage(0x5678);
    try std.testing.expectEqual(@as(u8, 0), burst.next());
    _ = burst.next();
    try std.testing.expectEqual(@as(u8, 0x56), burst.next());
}

test "the preamble words are the three the datasheet names" {
    try std.testing.expectEqual(@as(u16, 0x6000), preamble.command);
    try std.testing.expectEqual(@as(u16, 0x0000), preamble.write);
    try std.testing.expectEqual(@as(u16, 0x1000), preamble.read);
}

test "the default panel is the e-reader's 1072x1448 glass" {
    try std.testing.expectEqual(@as(u16, 1072), panel.width);
    try std.testing.expectEqual(@as(u16, 1448), panel.height);
    try std.testing.expectEqual(@as(usize, 1072 * 1448), panel.pixels());
}

test "a geometry parses as WxH within the side limit" {
    const g = try Geometry.parse("1872x1404");
    try std.testing.expectEqual(@as(u16, 1872), g.width);
    try std.testing.expectEqual(@as(u16, 1404), g.height);
    try std.testing.expectError(error.BadGeometry, Geometry.parse("0x10"));
    try std.testing.expectError(error.BadGeometry, Geometry.parse("4097x10"));
    try std.testing.expectError(error.BadGeometry, Geometry.parse("1072"));
    try std.testing.expectError(error.BadGeometry, Geometry.parse("ax5"));
}

test "Burst.next returns idle byte instead of panicking when exhausted" {
    var burst = Burst{};
    try std.testing.expectEqual(wire.idle_byte, burst.next());
    burst.stage(0x1234);
    for (0..wire.burst_bytes) |_| {
        _ = burst.next();
    }
    try std.testing.expectEqual(wire.idle_byte, burst.next());
}
