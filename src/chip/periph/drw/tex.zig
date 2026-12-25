//! The DRW texture source: where a textured blit gets its colour from.
//!
//! drw.zig scans a bounding box and limit.zig decides which pixels of it
//! are painted; this decides what colour each painted pixel starts as. With
//! CONTROL2.TEXTUREENABLE clear that is COLOR1 and nothing here runs. With
//! it set the engine walks a second pair of linear forms over the same box,
//! U and V, and reads a texel out of memory at TEXORIGIN.
//!
//! dev models none of it: board_periph_drw.c accepts the texture registers
//! and discards them (its line 641), then declines every render with a
//! source enabled, so a textured blit came back to a blank framebuffer and
//! the app passed. Every UI image, font glyph and icon on this part is a
//! textured blit, so that was most of the picture.
//!
//! Two coordinate generators, not one, because the hardware has two:
//!
//!   * U is plain sub-pixel, LUSTART + x*LUXADD + y*LUYADD in sixteenths
//!     (ra8_drw_regs.h `k_ra8_drw_subpixel_unit`), the same fixed point the
//!     six edge limiters use.
//!   * V arrives already scaled by TEXPITCH: the engine programs
//!     LVSTARTI = floor(Vs) * TEXPITCH, LVSTARTF = (Vs - floor(Vs)) *
//!     TEXPITCH, and the increments the same way, so the address adder adds
//!     U straight on and the second multiplier the row-unit model needed
//!     never exists (HUM Ch 62.6.3.2 p 3731). LVSTARTF and both halves of
//!     LVYXADDF are 16-bit fields holding those scaled texel counts, which
//!     is why they are plain integers here rather than a sub-texel fixed
//!     point: a Q0.16 field cannot even hold one scaled row. The HUM fixes
//!     which half of LVYXADDF is which too (Ch 62.2.24 p 3703: LVXADDF low,
//!     LVYADDF high), and marks LVSTARTF[31:16] as write-zero (Ch 62.2.21
//!     p 3702).
const std = @import("std");

const clut = @import("clut.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const memmap = @import("../../core/memmap.zig");
const texel = @import("texel.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

/// Register byte offsets (ra8_drw_regs.h, HUM Ch 62.2.13-62.2.32).
pub const off = struct {
    pub const lustart: u32 = 0x090;
    pub const luxadd: u32 = 0x094;
    pub const luyadd: u32 = 0x098;
    pub const lvstarti: u32 = 0x09C;
    pub const lvstartf: u32 = 0x0A0;
    pub const lvxaddi: u32 = 0x0A4;
    pub const lvyaddi: u32 = 0x0A8;
    pub const lvyxaddf: u32 = 0x0AC;
    pub const texpitch: u32 = 0x0B4;
    pub const texmask: u32 = 0x0B8;
    pub const texorigin: u32 = 0x0BC;
    pub const texcladdr: u32 = 0x0DC;
    pub const texcldata: u32 = 0x0E0;
    pub const texcloffset: u32 = 0x0E4;
    pub const colkey: u32 = 0x0E8;
};

/// CONTROL2 bits this file owns (HUM Ch 62.2.2 p 3690).
pub const control2 = struct {
    const clamp_x: u32 = 1 << 14;
    const clamp_y: u32 = 1 << 15;
    const filter_x: u32 = 1 << 16;
    const filter_y: u32 = 1 << 17;
    const rle_enable: u32 = 1 << 24;
    pub const clut_enable: u32 = 1 << 25;
    pub const colkey_enable: u32 = 1 << 26;
    const clut_565: u32 = 1 << 27;
};

/// The fixed point the coordinates arrive in, and the clamps the HUM puts
/// on the texture geometry registers (ra8_drw_regs.h pp 642-644, 690-691).
pub const limits = struct {
    const subpixel_shift: u5 = 4;
    const texpitch_max: u32 = 2048;
    /// TEXUMASK[10:0] and TEXVMASK[31:11], the fields the HUM puts TEXMASK
    /// in (Ch 62.2.16 p 3700). The texture width and height maximums sit
    /// behind those fields and are the programmer's to respect; the hardware
    /// only masks with what it was given.
    const umask_field: u32 = 0x7FF;
    const vmask_shift: u5 = 11;
    const vmask_field: u32 = 0x1F_FFFF;
    /// The fraction fields of LVSTARTF and LVYXADDF: 16 bits each, holding
    /// TEXPITCH-scaled texel counts (HUM Ch 62.2.21 p 3702, 62.2.24 p 3703).
    const fraction_field: u32 = 0xFFFF;
    const fraction_half_shift: u5 = 16;
    /// RGB of an ARGB8888 word, which is what the colour key compares.
    pub const rgb_mask: u32 = 0x00FF_FFFF;
};

/// Why a textured render cannot be sampled, as against merely producing no
/// pixel at one coordinate.
pub const Refusal = enum {
    /// A READFORMAT code with no documented width.
    format,
    /// An indexed format with CONTROL2.CLUTENABLE clear: the texel is an
    /// index into a palette the engine was told not to read.
    no_clut,
    /// Bilinear filtering, which weights four texels by the sub-texel
    /// fraction. Not modelled: nearest here would be a different picture.
    filtered,
    /// An RLE-compressed source, a second decoder entirely.
    rle,
    /// TEXORIGIN or TEXPITCH never programmed, or TEXPITCH past the
    /// documented 2048 clamp.
    geometry,
};

/// One texture coordinate pair for one pixel of the bounding box.
const Coord = struct {
    u: i64,
    v: i64,
};

/// The texture source: the registers, the palette, and the counters behind
/// the end-of-run line.
pub const Source = struct {
    lustart: i32 = 0,
    luxadd: i32 = 0,
    luyadd: i32 = 0,
    lvstarti: i32 = 0,
    lvstartf: u32 = 0,
    lvxaddi: i32 = 0,
    lvyaddi: i32 = 0,
    lvyxaddf: u32 = 0,
    texpitch: u32 = 0,
    texmask: u32 = 0,
    texorigin: u32 = 0,
    colkey: u32 = 0,

    palette: clut.Clut = .{},

    /// Texels sampled, and the ones that produced no pixel.
    texels: u64 = 0,
    keyed: u64 = 0,
    /// Coordinates that fell outside the texture and were wrapped or
    /// clamped back into it.
    wrapped: u64 = 0,
    /// Texel reads that went nowhere mapped, and ones aimed outside RAM.
    faults: u64 = 0,
    off_ram: u64 = 0,

    /// Take a texture register write, or report that the offset is not one.
    pub fn latch(self: *Source, offset: u32, value: u32) bool {
        const signed: i32 = @bitCast(value);
        switch (offset) {
            off.lustart => self.lustart = signed,
            off.luxadd => self.luxadd = signed,
            off.luyadd => self.luyadd = signed,
            off.lvstarti => self.lvstarti = signed,
            off.lvstartf => self.lvstartf = value,
            off.lvxaddi => self.lvxaddi = signed,
            off.lvyaddi => self.lvyaddi = signed,
            off.lvyxaddf => self.lvyxaddf = value,
            off.texpitch => self.texpitch = value,
            off.texmask => self.texmask = value,
            off.texorigin => self.texorigin = value,
            off.texcladdr => self.palette.setAddress(value),
            off.texcldata => self.palette.push(value),
            off.texcloffset => self.palette.setOffset(value),
            off.colkey => self.colkey = value,
            else => return false,
        }
        return true;
    }

    /// What the source holds for a register, so a narrow store keeps the
    /// lanes it does not name. Null when the offset is not a texture
    /// register; TEXCLDATA is consumed by its write and holds nothing, so it
    /// answers zero rather than a palette entry.
    pub fn held(self: *const Source, offset: u32) ?u32 {
        return switch (offset) {
            off.lustart => @bitCast(self.lustart),
            off.luxadd => @bitCast(self.luxadd),
            off.luyadd => @bitCast(self.luyadd),
            off.lvstarti => @bitCast(self.lvstarti),
            off.lvstartf => self.lvstartf,
            off.lvxaddi => @bitCast(self.lvxaddi),
            off.lvyaddi => @bitCast(self.lvyaddi),
            off.lvyxaddf => self.lvyxaddf,
            off.texpitch => self.texpitch,
            off.texmask => self.texmask,
            off.texorigin => self.texorigin,
            off.texcladdr => self.palette.cursor,
            off.texcldata => 0,
            off.texcloffset => self.palette.offset,
            off.colkey => self.colkey,
            else => null,
        };
    }

    /// Why this texture configuration cannot be sampled, or null when it can.
    pub fn refusal(self: *const Source, control2_word: u32) ?Refusal {
        if (control2_word & control2.rle_enable != 0) return .rle;
        if (control2_word & (control2.filter_x | control2.filter_y) != 0) return .filtered;
        const format = texel.Format.decode(control2_word);
        if (format.bits() == null) return .format;
        if (format.indexed() and control2_word & control2.clut_enable == 0) return .no_clut;
        if (self.texorigin == 0 or self.texpitch == 0) return .geometry;
        if (self.texpitch > limits.texpitch_max) return .geometry;
        return null;
    }

    /// The raw U and V for one pixel of the bounding box, before the mask.
    /// U comes out in texels; V comes out already TEXPITCH-scaled, the
    /// linear texel index the address adder consumes (HUM Ch 62.6.3.2
    /// p 3731), with the fraction fields added in as the scaled counts they
    /// hold rather than shifted as a sub-texel fixed point.
    fn coordinate(self: *const Source, column: u32, row: u32) Coord {
        const x: i64 = column;
        const y: i64 = row;
        const u_sub = @as(i64, self.lustart) + x * self.luxadd + y * self.luyadd;
        const scaled = @as(i64, self.lvstarti) + x * self.lvxaddi + y * self.lvyaddi;
        const fraction = @as(i64, self.lvstartf & limits.fraction_field) +
            x * (self.lvyxaddf & limits.fraction_field) +
            y * (self.lvyxaddf >> limits.fraction_half_shift);
        return .{
            .u = u_sub >> limits.subpixel_shift,
            .v = scaled + fraction,
        };
    }

    /// Descriptor for an unrotated 1:1 byte-aligned texture blit whose
    /// horizontal coordinates stay inside TEXUMASK without wrapping.
    pub const LinearRow = struct {
        format: texel.Format,
        bpp: u32,
        u_start: u32,
        v_mask: u32,
        v_start: i64,
        v_step: i64,
        colkey_enabled: bool,
    };

    /// Return a LinearRow descriptor when every row is a contiguous 1:1 texel
    /// span with no horizontal wrapping, or null to use per-pixel sampling.
    pub fn linearRow(self: *const Source, control2_word: u32, width: u32) ?LinearRow {
        const format = texel.Format.decode(control2_word);
        const bpp_bits = format.bits() orelse return null;
        if (bpp_bits != 8 and bpp_bits != 16 and bpp_bits != 32) return null;
        const unit_u: i32 = @as(i32, 1) << limits.subpixel_shift;
        if (self.luxadd != unit_u or self.luyadd != 0) return null;
        if (self.lvxaddi != 0 or (self.lvyxaddf & limits.fraction_field) != 0) return null;
        const bound = self.masks();
        const u_start = @as(i64, self.lustart) >> limits.subpixel_shift;
        if (u_start < 0 or u_start + @as(i64, width) - 1 > bound.u) return null;
        return .{
            .format = format,
            .bpp = bpp_bits / 8,
            .u_start = @intCast(u_start),
            .v_mask = bound.v,
            .v_start = @as(i64, self.lvstarti) + @as(i64, self.lvstartf & limits.fraction_field),
            .v_step = @as(i64, self.lvyaddi) + @as(i64, self.lvyxaddf >> limits.fraction_half_shift),
            .colkey_enabled = control2_word & control2.colkey_enable != 0,
        };
    }

    /// Expand a raw texel value to ARGB8888 using the programmed format/CLUT.
    pub fn expandTexel(self: *const Source, format: texel.Format, control2_word: u32, raw: u32) u32 {
        return self.colour(format, control2_word, raw);
    }

    /// TEXMASK's two fields, decoded where the HUM puts them (Ch 62.2.16
    /// p 3700): TEXUMASK[10:0] on the U side, TEXVMASK[31:11] on the V
    /// side, the V one carrying TEXPITCH * (height - 1) rather than a row
    /// count.
    pub fn masks(self: *const Source) struct { u: u32, v: u32 } {
        return .{
            .u = self.texmask & limits.umask_field,
            .v = self.texmask >> limits.vmask_shift & limits.vmask_field,
        };
    }

    /// The colour one pixel of the bounding box starts as, or null when the
    /// texture says not to paint it at all.
    pub fn sample(self: *Source, memory: Guest, control2_word: u32, column: u32, row: u32) ?u32 {
        const format = texel.Format.decode(control2_word);
        const width = format.bits() orelse return null;
        const raw = self.fetch(memory, format, width, control2_word, column, row) orelse return null;
        self.texels +%= 1;
        const shade = self.colour(format, control2_word, raw);
        if (control2_word & control2.colkey_enable != 0 and
            shade & limits.rgb_mask == self.colkey & limits.rgb_mask)
        {
            self.keyed +%= 1;
            return null;
        }
        return shade;
    }

    /// A raw texel out of memory, with the coordinate folded into the
    /// texture first.
    fn fetch(
        self: *Source,
        memory: Guest,
        format: texel.Format,
        width: u32,
        control2_word: u32,
        column: u32,
        row: u32,
    ) ?u32 {
        _ = format;
        const raw_coord = self.coordinate(column, row);
        const bound = self.masks();
        const u = self.fold(raw_coord.u, bound.u, control2_word & control2.clamp_x != 0);
        const v = self.fold(raw_coord.v, bound.v, control2_word & control2.clamp_y != 0);
        // V lands here already TEXPITCH-scaled and U adds straight on; the
        // second multiply a row-unit V needed is the one the HUM's
        // pre-scaling saves (Ch 62.6.3.2 p 3731).
        const at = (@as(u64, v) + u) * width;
        const byte = @as(u64, self.texorigin) + at / 8;
        if (byte > std.math.maxInt(u32) - 4) {
            self.faults +%= 1;
            return null;
        }
        const address: u32 = @intCast(byte);
        // A texture lives in memory the engine can reach, not in the
        // peripheral window and not in the core's own TCM: dev never read one
        // at all, so this is the first chance to say where it is.
        if (!memmap.initiatorHolds(address, 4)) {
            self.off_ram +%= 1;
            return null;
        }
        var window = @as([4]u8, @splat(0));
        memory.read(address, window[0..]) catch {
            self.faults +%= 1;
            return null;
        };
        return texel.extract(width, @intCast(at % 8), window);
    }

    /// One coordinate inside the texture: clamped to the mask, or wrapped
    /// around it, counting either way because a blit that leaves its own
    /// texture is usually a UV programming bug.
    fn fold(self: *Source, value: i64, mask: u32, clamped: bool) u32 {
        if (value >= 0 and value <= mask) return @intCast(value);
        self.wrapped +%= 1;
        if (clamped) return if (value < 0) 0 else mask;
        if (mask == 0) return 0;
        // The register is a mask and the HUM's wrap is that mask applied
        // (Ch 62.2.16 p 3700): a whole TEXPITCH past the last row lands back
        // on row zero because the row bits wrap under it, and a negative
        // coordinate rides the same two's-complement wrap onto the far edge.
        // For the U mask, width - 1, that is the wrap-around modulo the HUM
        // allows any power-of-two width for (Ch 62.2.16 p 3700).
        return @intCast(@as(u64, @bitCast(value)) & @as(u64, mask));
    }

    /// A raw texel as an ARGB8888 colour, through the palette when the
    /// format is an indexed one.
    fn colour(self: *const Source, format: texel.Format, control2_word: u32, raw: u32) u32 {
        if (!format.indexed()) return format.expand(raw);
        const entry = self.palette.lookup(format.index(raw), control2_word & control2.clut_565 != 0);
        const carried = format.carriedAlpha(raw) orelse return entry;
        return entry & limits.rgb_mask | carried << 24;
    }

    pub fn quiet(self: *const Source) bool {
        return self.texels == 0 and self.wrapped == 0 and self.faults == 0 and self.off_ram == 0;
    }
};

const tex = @This();

const test_texel = chip_root.periph.drw.texel;

/// An SRAM address a texture can live at, which memmap.initiatorHolds admits.
const tex_base: u32 = 0x2200_0000;

fn readFormat(code: u32) u32 {
    const high = code >> test_texel.field.high_position & test_texel.field.high_mask;
    const low = code & test_texel.field.low_mask;
    return high << test_texel.field.high_shift | low << test_texel.field.low_shift;
}

/// A source with a texture programmed: 8x8 texels, origin in SRAM, and the
/// masks that make a coordinate outside it wrap.
fn programmed() tex.Source {
    var source = tex.Source{};
    _ = source.latch(tex.off.texorigin, tex_base);
    _ = source.latch(tex.off.texpitch, 8);
    _ = source.latch(tex.off.texmask, 56 << 11 | 7);
    return source;
}

test "the texture registers latch and every other offset is left alone" {
    var source = tex.Source{};
    try std.testing.expect(source.latch(tex.off.lustart, 0x10));
    try std.testing.expect(source.latch(tex.off.texpitch, 64));
    try std.testing.expect(source.latch(tex.off.colkey, 0x00FF_00FF));
    try std.testing.expect(!source.latch(0x064, 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(i32, 0x10), source.lustart);
    try std.testing.expectEqual(@as(u32, 64), source.texpitch);
    try std.testing.expectEqual(@as(u32, 0x00FF_00FF), source.colkey);
}

test "U is sub-pixel: sixteen steps of LUXADD move one texel" {
    var source = tex.Source{};
    _ = source.latch(tex.off.luxadd, 1);
    _ = source.latch(tex.off.luyadd, 16);
    try std.testing.expectEqual(@as(i64, 0), source.coordinate(15, 0).u);
    try std.testing.expectEqual(@as(i64, 1), source.coordinate(16, 0).u);
    try std.testing.expectEqual(@as(i64, 3), source.coordinate(0, 3).u);
}

test "a negative U start stays negative until it crosses zero" {
    var source = tex.Source{};
    _ = source.latch(tex.off.lustart, @bitCast(@as(i32, -32)));
    _ = source.latch(tex.off.luxadd, 16);
    try std.testing.expectEqual(@as(i64, -2), source.coordinate(0, 0).u);
    try std.testing.expectEqual(@as(i64, 0), source.coordinate(2, 0).u);
}

test "V's fraction is TEXPITCH-scaled texels that carry across rows" {
    var source = tex.Source{};
    // Vs = 1.5 rows and dv/dx = 0.25 rows at TEXPITCH 8: the start is
    // 12 texels into the texture and each column adds 2 texels, so the
    // walk carries past a whole row boundary on its own.
    _ = source.latch(tex.off.lvstarti, 8);
    _ = source.latch(tex.off.lvstartf, 4);
    _ = source.latch(tex.off.lvyxaddf, 2);
    try std.testing.expectEqual(@as(i64, 12), source.coordinate(0, 0).v);
    try std.testing.expectEqual(@as(i64, 14), source.coordinate(1, 0).v);
    try std.testing.expectEqual(@as(i64, 16), source.coordinate(2, 0).v);
    try std.testing.expectEqual(@as(i64, 20), source.coordinate(4, 0).v);
}

test "LVSTARTF keeps only the 16 bits the HUM documents" {
    var source = tex.Source{};
    _ = source.latch(tex.off.lvstartf, 0x0002_0004);
    try std.testing.expectEqual(@as(i64, 4), source.coordinate(0, 0).v);
}

test "the LVYXADDF halves step X and Y apart" {
    var source = tex.Source{};
    // HUM Ch 62.2.24 p 3703: LVXADDF low, LVYADDF high. At TEXPITCH 8 the
    // halves here are a quarter and half of a row per step.
    _ = source.latch(tex.off.lvyxaddf, 4 << 16 | 2);
    try std.testing.expectEqual(@as(i64, 18), source.coordinate(9, 0).v);
    try std.testing.expectEqual(@as(i64, 8), source.coordinate(0, 2).v);
    try std.testing.expectEqual(@as(i64, 36), source.coordinate(0, 9).v);
    try std.testing.expectEqual(@as(i64, 0), source.coordinate(0, 0).v);
}

test "TEXMASK decodes as TEXUMASK[10:0] beside TEXVMASK[31:11]" {
    var source = tex.Source{};
    _ = source.latch(tex.off.texmask, 0xFFFF_FFFF);
    const bound = source.masks();
    try std.testing.expectEqual(@as(u32, tex.limits.umask_field), bound.u);
    try std.testing.expectEqual(@as(u32, tex.limits.vmask_field), bound.v);
    // The shape an 8x8 texture at TEXPITCH 8 is programmed with.
    _ = source.latch(tex.off.texmask, 56 << 11 | 7);
    const eight = source.masks();
    try std.testing.expectEqual(@as(u32, 7), eight.u);
    try std.testing.expectEqual(@as(u32, 56), eight.v);
}

test "an RLE source, a filtered one and an unknown format are all refused" {
    var source = programmed();
    try std.testing.expectEqual(tex.Refusal.rle, source.refusal(tex.control2.rle_enable).?);
    try std.testing.expectEqual(tex.Refusal.filtered, source.refusal(tex.control2.filter_x).?);
    try std.testing.expectEqual(tex.Refusal.filtered, source.refusal(tex.control2.filter_y).?);
    try std.testing.expectEqual(tex.Refusal.format, source.refusal(readFormat(0x7)).?);
}

test "an indexed format with the CLUT disabled is refused, enabled it is not" {
    var source = programmed();
    try std.testing.expectEqual(tex.Refusal.no_clut, source.refusal(readFormat(0x9)).?);
    try std.testing.expectEqual(@as(?tex.Refusal, null), source.refusal(readFormat(0x9) | tex.control2.clut_enable));
}

test "a texture with no origin or pitch, or a pitch past the clamp, is refused" {
    var bare = tex.Source{};
    try std.testing.expectEqual(tex.Refusal.geometry, bare.refusal(0).?);
    _ = bare.latch(tex.off.texorigin, tex_base);
    try std.testing.expectEqual(tex.Refusal.geometry, bare.refusal(0).?);
    _ = bare.latch(tex.off.texpitch, tex.limits.texpitch_max + 1);
    try std.testing.expectEqual(tex.Refusal.geometry, bare.refusal(0).?);
    _ = bare.latch(tex.off.texpitch, tex.limits.texpitch_max);
    try std.testing.expectEqual(@as(?tex.Refusal, null), bare.refusal(0));
}

test "a plain ARGB8888 texel comes back as it was stored" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0xFF11_2233);
    var source = programmed();
    const word = readFormat(0x2);
    try std.testing.expectEqual(@as(?u32, 0xFF11_2233), source.sample(memory, word, 0, 0));
    try std.testing.expectEqual(@as(u64, 1), source.texels);
}

test "the V coordinate steps a whole texture row, not a texel" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base + 8 * 4, 0xFF44_5566);
    var source = programmed();
    _ = source.latch(tex.off.lvyaddi, 8);
    try std.testing.expectEqual(@as(?u32, 0xFF44_5566), source.sample(memory, readFormat(0x2), 0, 1));
}

test "four I4 texels share a byte, low nibble first" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0x0000_0021);
    var source = programmed();
    _ = source.latch(tex.off.texcladdr, 0);
    _ = source.latch(tex.off.texcldata, 0xFF00_0000);
    _ = source.latch(tex.off.texcldata, 0xFF00_00FF);
    _ = source.latch(tex.off.texcldata, 0xFF00_FF00);
    _ = source.latch(tex.off.luxadd, 16);
    const word = readFormat(0xA) | tex.control2.clut_enable;
    try std.testing.expectEqual(@as(?u32, 0xFF00_00FF), source.sample(memory, word, 0, 0));
    try std.testing.expectEqual(@as(?u32, 0xFF00_FF00), source.sample(memory, word, 1, 0));
}

test "ACLUT44 takes its colour from the palette and its alpha from the texel" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0x0000_0081);
    var source = programmed();
    _ = source.latch(tex.off.texcladdr, 1);
    _ = source.latch(tex.off.texcldata, 0xFF11_2233);
    const word = readFormat(0x5) | tex.control2.clut_enable;
    const got = source.sample(memory, word, 0, 0).?;
    try std.testing.expectEqual(@as(u32, 0x11_2233), got & tex.limits.rgb_mask);
    try std.testing.expectEqual(@as(u32, 0x88), got >> 24);
}

test "a 565 palette is expanded, a plain one is not" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0x0000_0000);
    var source = programmed();
    _ = source.latch(tex.off.texcladdr, 0);
    _ = source.latch(tex.off.texcldata, 0xF800);
    const word = readFormat(0x9) | tex.control2.clut_enable;
    try std.testing.expectEqual(@as(?u32, 0xF800), source.sample(memory, word, 0, 0));
    try std.testing.expectEqual(@as(?u32, 0xFFFF_0000), source.sample(memory, word | tex.control2.clut_565, 0, 0));
}

test "a colour-keyed texel paints nothing, and the key ignores alpha" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0xFF00_FF00);
    var source = programmed();
    _ = source.latch(tex.off.colkey, 0x0000_FF00);
    const word = readFormat(0x2) | tex.control2.colkey_enable;
    try std.testing.expectEqual(@as(?u32, null), source.sample(memory, word, 0, 0));
    try std.testing.expectEqual(@as(u64, 1), source.keyed);
    try std.testing.expectEqual(@as(?u32, 0xFF00_FF00), source.sample(memory, readFormat(0x2), 0, 0));
}

test "a coordinate past the mask wraps, and is counted" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0xFF00_0001);
    var source = programmed();
    _ = source.latch(tex.off.luxadd, 16);
    try std.testing.expectEqual(@as(?u32, 0xFF00_0001), source.sample(memory, readFormat(0x2), 8, 0));
    try std.testing.expectEqual(@as(u64, 1), source.wrapped);
}

test "with the clamp bits set the coordinate stops at the edge instead" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base + 7 * 4, 0xFF99_9999);
    var source = programmed();
    _ = source.latch(tex.off.luxadd, 16);
    const word = readFormat(0x2) | tex.control2.clamp_x;
    try std.testing.expectEqual(@as(?u32, 0xFF99_9999), source.sample(memory, word, 9, 0));
    try std.testing.expectEqual(@as(u64, 1), source.wrapped);
}

test "a negative coordinate wraps to the far edge, or clamps to zero" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0xFF00_0001);
    try memory.writeWord(tex_base + 7 * 4, 0xFF00_0007);
    var source = programmed();
    _ = source.latch(tex.off.lustart, @bitCast(@as(i32, -16)));
    try std.testing.expectEqual(@as(?u32, 0xFF00_0007), source.sample(memory, readFormat(0x2), 0, 0));
    try std.testing.expectEqual(
        @as(?u32, 0xFF00_0001),
        source.sample(memory, readFormat(0x2) | tex.control2.clamp_x, 0, 0),
    );
}

test "a V step past the last row wraps to row zero, and is counted" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base, 0xFFAA_BBCC);
    var source = programmed();
    _ = source.latch(tex.off.lvyaddi, 8);
    try std.testing.expectEqual(@as(?u32, 0xFFAA_BBCC), source.sample(memory, readFormat(0x2), 0, 8));
    try std.testing.expectEqual(@as(u64, 1), source.wrapped);
}

test "a V step past the last row clamps to the last row with the clamp bit" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    try memory.writeWord(tex_base + 56 * 4, 0xFF77_7777);
    var source = programmed();
    _ = source.latch(tex.off.lvyaddi, 8);
    const word = readFormat(0x2) | tex.control2.clamp_y;
    try std.testing.expectEqual(@as(?u32, 0xFF77_7777), source.sample(memory, word, 0, 8));
    try std.testing.expectEqual(@as(u64, 1), source.wrapped);
}

test "a stride wider than the texture keeps the row gap the V mask knows" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    // A texture eight texels wide living in a sixteen-texel-wide buffer:
    // TEXUMASK still 7, TEXVMASK = 16 * (8 - 1), and row one starts at
    // texel 16, not texel 8.
    var source = tex.Source{};
    _ = source.latch(tex.off.texorigin, tex_base);
    _ = source.latch(tex.off.texpitch, 16);
    _ = source.latch(tex.off.texmask, 112 << 11 | 7);
    _ = source.latch(tex.off.lvyaddi, 16);
    _ = source.latch(tex.off.luxadd, 16);
    try memory.writeWord(tex_base + 18 * 4, 0xFFDD_CCCC);
    try std.testing.expectEqual(@as(?u32, 0xFFDD_CCCC), source.sample(memory, readFormat(0x2), 2, 1));
}

test "a texture outside RAM is not read, and is counted apart from a fault" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    var source = tex.Source{};
    _ = source.latch(tex.off.texorigin, 0x4000_0000);
    _ = source.latch(tex.off.texpitch, 8);
    try std.testing.expectEqual(@as(?u32, null), source.sample(memory, readFormat(0x2), 0, 0));
    try std.testing.expectEqual(@as(u64, 1), source.off_ram);
    try std.testing.expectEqual(@as(u64, 0), source.faults);
    try std.testing.expectEqual(@as(u64, 0), source.texels);
}

test "a fresh source is quiet and a sampled one is not" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    var source = programmed();
    try std.testing.expect(source.quiet());
    _ = source.sample(memory, readFormat(0x2), 0, 0);
    try std.testing.expect(!source.quiet());
}

test "a source answers what it holds for a register, and nothing for another's" {
    var source = tex.Source{};
    _ = source.latch(tex.off.texorigin, tex_base);
    _ = source.latch(tex.off.texpitch, 8);
    _ = source.latch(tex.off.colkey, 0x00FF_00FF);
    try std.testing.expectEqual(@as(?u32, tex_base), source.held(tex.off.texorigin));
    try std.testing.expectEqual(@as(?u32, 8), source.held(tex.off.texpitch));
    try std.testing.expectEqual(@as(?u32, 0x00FF_00FF), source.held(tex.off.colkey));
    try std.testing.expectEqual(@as(?u32, null), source.held(0x064));
}

test "the palette cursor and offset read back, and TEXCLDATA holds nothing" {
    var source = tex.Source{};
    _ = source.latch(tex.off.texcladdr, 0x12);
    _ = source.latch(tex.off.texcloffset, 0x34);
    _ = source.latch(tex.off.texcldata, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(?u32, 0x13), source.held(tex.off.texcladdr));
    try std.testing.expectEqual(@as(?u32, 0x34), source.held(tex.off.texcloffset));
    try std.testing.expectEqual(@as(?u32, 0), source.held(tex.off.texcldata));
}
