//! The DRW blend unit: what one pixel becomes when the engine draws over it.
//!
//! Split out of drw.zig because it is a different thing: drw.zig is a
//! register window and a rasterizer walking a bounding box, this is the
//! arithmetic that decides the pixel it stores. Every rule here was measured
//! on an EK-RA8D2 for the C tree's issues #247 and #170 and ported from
//! board_periph_drw.c on dev; none of it is the datasheet ideal.
//!
//! Two of those measurements are traps a driver falls into silently:
//!
//!   * The reset blend factors are fS = fD = 1, so a plain fill ADDS to what
//!     is already there. Filling 0xFF00FF00 over 0x00000010 gives 0xFF00FF10
//!     on the bench, not the colour asked for; CONTROL2.BDI is what makes it
//!     a replace.
//!   * With CONTROL2.USEACB clear the stored alpha byte does not come from
//!     the colour blend at all, it comes from the WRITEALPHA mux, and that
//!     mux resets to "take COLOR2's alpha". COLOR2 is 0 for a plain fill, so
//!     an opaque fill reads back fully transparent. That is exactly what
//!     issue #170 was.

const std = @import("std");

/// CONTROL2 bit positions (HUM Ch 62.2.2 pp 3691-3694).
pub const control2 = struct {
    pub const pattern_enable: u32 = 1 << 0;
    pub const texture_enable: u32 = 1 << 1;
    /// USEACB: blend the alpha channel instead of using the WRITEALPHA mux.
    const use_acb: u32 = 1 << 3;
    const alpha_src_factor: u32 = 1 << 6;
    const alpha_dst_factor: u32 = 1 << 7;
    /// WRITEFORMAT[2] sits on its own, eleven bits below the low two.
    const format_high: u32 = 1 << 8;
    const src_factor: u32 = 1 << 9;
    const dst_factor: u32 = 1 << 10;
    const src_invert: u32 = 1 << 11;
    pub const dst_invert: u32 = 1 << 12;
    pub const format_low_shift: u5 = 20;
    const format_low_mask: u32 = 0x3;
    pub const write_alpha_shift: u5 = 22;
    const write_alpha_mask: u32 = 0x3;
    const alpha_src_invert: u32 = 1 << 28;
    const alpha_dst_invert: u32 = 1 << 29;
};

/// ARGB8888 channel positions, and the fixed-point constants the bench
/// composite is reproduced bit-exactly with.
pub const channel = struct {
    pub const mask: u32 = 0xFF;
    const alpha_shift: u5 = 24;
    pub const red_shift: u5 = 16;
    pub const green_shift: u5 = 8;
    /// Factor 1.0, expressed over 255.
    pub const one: u32 = 255;
    /// Round to nearest rather than truncate: out = (num + 127) / 255.
    pub const round: u32 = 127;
};

/// WRITEFORMAT[2:0]: the framebuffer format the engine stores through
/// (HUM Ch 62.2.2 p 3692). Codes 4..7 are prohibited and take the 32-bit
/// width on silicon, which is why they are named rather than left out.
pub const Format = enum(u3) {
    a8 = 0,
    rgb565 = 1,
    argb8888 = 2,
    argb4444 = 3,
    reserved4 = 4,
    reserved5 = 5,
    reserved6 = 6,
    reserved7 = 7,

    pub fn bytesPerPixel(self: Format) u32 {
        return switch (self) {
            .a8 => 1,
            .rgb565, .argb4444 => 2,
            else => 4,
        };
    }
};

/// WRITEALPHA[1:0]: where the stored alpha byte comes from with USEACB
/// clear (HUM Ch 62.2.2 p 3694, Figure 62.23 p 3734). Bench-measured with
/// COLOR1 = 0xFF00FF00: code 0 took COLOR2's alpha byte and COLOR2's RGB did
/// not leak into the result.
const WriteAlpha = enum(u2) {
    color2 = 0,
    source = 1,
    zero = 2,
    framebuffer = 3,
};

/// One blend factor, as the two CONTROL2 bits that select it.
const Factor = struct {
    is_alpha: bool,
    invert: bool,

    /// HUM Ch 62.6.5.1 p 3733: 1 when both bits are clear, alpha when
    /// is_alpha stands alone, 0 when invert stands alone, 1 - alpha when
    /// both are set.
    fn numerator(self: Factor, alpha: u32) u32 {
        if (self.is_alpha) return if (self.invert) channel.one - alpha else alpha;
        return if (self.invert) 0 else channel.one;
    }
};

/// How CONTROL2 is currently programmed, decoded once per render instead of
/// bit-twiddled per pixel.
pub const Style = struct {
    format: Format,
    write_alpha: WriteAlpha,
    blend_alpha: bool,
    src: Factor,
    dst: Factor,
    alpha_src: Factor,
    alpha_dst: Factor,
    /// A pattern source, which this model does not read: a render asking
    /// for one is declined rather than guessed at.
    patterned: bool,
    /// A texture source, which tex.zig reads for real.
    textured: bool,

    pub fn decode(word: u32) Style {
        const low = word >> control2.format_low_shift & control2.format_low_mask;
        const high: u32 = if (word & control2.format_high != 0) 0x4 else 0;
        const write_alpha: u2 = @intCast(word >> control2.write_alpha_shift & control2.write_alpha_mask);
        return .{
            .format = @fromBackingInt(@intCast(@as(u3, @intCast(low | high)))),
            .write_alpha = @fromBackingInt(write_alpha),
            .blend_alpha = word & control2.use_acb != 0,
            .src = .{ .is_alpha = word & control2.src_factor != 0, .invert = word & control2.src_invert != 0 },
            .dst = .{ .is_alpha = word & control2.dst_factor != 0, .invert = word & control2.dst_invert != 0 },
            .alpha_src = .{
                .is_alpha = word & control2.alpha_src_factor != 0,
                .invert = word & control2.alpha_src_invert != 0,
            },
            .alpha_dst = .{
                .is_alpha = word & control2.alpha_dst_factor != 0,
                .invert = word & control2.alpha_dst_invert != 0,
            },
            .patterned = word & control2.pattern_enable != 0,
            .textured = word & control2.texture_enable != 0,
        };
    }

    /// Composite COLOR1 over one destination pixel, in ARGB8888 space.
    pub fn shade(self: Style, color1: u32, color2: u32, dst: u32) u32 {
        const src_a = part(color1, channel.alpha_shift);
        const fs = self.src.numerator(src_a);
        const fd = self.dst.numerator(src_a);
        const r = mix(part(color1, channel.red_shift), part(dst, channel.red_shift), fs, fd);
        const g = mix(part(color1, channel.green_shift), part(dst, channel.green_shift), fs, fd);
        const b = mix(part(color1, 0), part(dst, 0), fs, fd);
        const a = self.alpha(src_a, part(dst, channel.alpha_shift), color2);
        return a << channel.alpha_shift | r << channel.red_shift | g << channel.green_shift | b;
    }

    /// The stored alpha byte: blended when USEACB is set, otherwise whatever
    /// the WRITEALPHA mux selects.
    pub fn alpha(self: Style, src_a: u32, dst_a: u32, color2: u32) u32 {
        if (self.blend_alpha) {
            // HUM Ch 62.6.5.2 p 3734: the same formula shape, its own factors.
            return mix(src_a, dst_a, self.alpha_src.numerator(src_a), self.alpha_dst.numerator(src_a));
        }
        return switch (self.write_alpha) {
            .color2 => part(color2, channel.alpha_shift),
            .source => src_a,
            .zero => 0,
            .framebuffer => dst_a,
        };
    }

    /// Narrow an ARGB8888 result to the programmed framebuffer format.
    pub fn pack(self: Style, argb: u32) u32 {
        const a = part(argb, channel.alpha_shift);
        const r = part(argb, channel.red_shift);
        const g = part(argb, channel.green_shift);
        const b = part(argb, 0);
        return switch (self.format) {
            .a8 => a,
            .rgb565 => (r >> 3) << 11 | (g >> 2) << 5 | b >> 3,
            .argb4444 => (a >> 4) << 12 | (r >> 4) << 8 | (g >> 4) << 4 | b >> 4,
            else => argb,
        };
    }

    /// Pre-evaluated blend numerators for a fixed source alpha.
    pub const Factors = struct {
        src: u32,
        dst: u32,
        alpha_src: u32,
        alpha_dst: u32,
    };

    /// Evaluate all four blend numerators once for a constant source alpha.
    pub fn factors(self: Style, src_a: u32) Factors {
        return .{
            .src = self.src.numerator(src_a),
            .dst = self.dst.numerator(src_a),
            .alpha_src = self.alpha_src.numerator(src_a),
            .alpha_dst = self.alpha_dst.numerator(src_a),
        };
    }

    /// True when neither RGB nor alpha depends on the destination pixel.
    pub fn ignoresDestination(self: Style, src_a: u32) bool {
        if (self.dst.numerator(src_a) != 0) return false;
        if (self.blend_alpha) return self.alpha_dst.numerator(src_a) == 0;
        return self.write_alpha != .framebuffer;
    }

    /// True when destination is ignored for every possible source alpha.
    pub fn isConstantReplace(self: Style) bool {
        if (self.dst.is_alpha or !self.dst.invert) return false;
        if (self.blend_alpha) return !self.alpha_dst.is_alpha and self.alpha_dst.invert;
        return self.write_alpha != .framebuffer;
    }

    /// True when an RGB565 destination receives source RGB unmodified (fs=1, fd=0).
    pub fn isDirectRgb565Replace(self: Style) bool {
        return self.format == .rgb565 and !self.src.is_alpha and !self.src.invert and
            !self.dst.is_alpha and self.dst.invert;
    }

    /// Expand a packed framebuffer pixel back to ARGB8888 before blending.
    pub fn unpack(self: Style, raw: u32) u32 {
        return switch (self.format) {
            .a8 => (raw & 0xFF) << channel.alpha_shift,
            .rgb565 => blk: {
                const r = (raw >> 11) & 0x1F;
                const g = (raw >> 5) & 0x3F;
                const b = raw & 0x1F;
                break :blk 0xFF00_0000 | ((r << 3 | r >> 2) << 16) | ((g << 2 | g >> 4) << 8) | (b << 3 | b >> 2);
            },
            .argb4444 => ((raw >> 12 & 0xF) * 0x11) << 24 | ((raw >> 8 & 0xF) * 0x11) << 16 |
                ((raw >> 4 & 0xF) * 0x11) << 8 | (raw & 0xF) * 0x11,
            else => raw,
        };
    }
};

/// One 8-bit channel of an ARGB8888 word.
pub fn part(argb: u32, shift: u5) u32 {
    return argb >> shift & channel.mask;
}

/// src * fs + dst * fd for one channel, rounded to nearest and saturated.
pub fn mix(src: u32, dst: u32, fs: u32, fd: u32) u32 {
    const numerator = src * fs + dst * fd + channel.round;
    return @min(numerator / channel.one, channel.mask);
}

const blend = @This();

/// The reset CONTROL2: no invert bits, so both factors are 1, and
/// WRITEALPHA = 00, so the stored alpha comes from COLOR2.
const reset_style = blend.Style.decode(0);

/// A fill that replaces rather than adds: BDI alone.
fn replacing() blend.Style {
    return blend.Style.decode(blend.control2.dst_invert);
}

test "the reset factors are both one, so a fill adds to the framebuffer" {
    try std.testing.expect(!reset_style.src.is_alpha);
    try std.testing.expect(!reset_style.src.invert);
    try std.testing.expectEqual(@as(u32, 255), reset_style.src.numerator(0x80));
    try std.testing.expectEqual(@as(u32, 255), reset_style.dst.numerator(0x80));
}

test "bench: 0xFF00FF00 over 0x00000010 adds to 0xFF00FF10 without BDI" {
    const out = reset_style.shade(0xFF00FF00, 0xFF00_0000, 0x0000_0010);
    try std.testing.expectEqual(@as(u32, 0xFF00FF10), out);
}

test "bench: the same fill with BDI replaces, giving 0xFF00FF00" {
    const out = replacing().shade(0xFF00FF00, 0xFF00_0000, 0x0000_0010);
    try std.testing.expectEqual(@as(u32, 0xFF00FF00), out);
}

test "issue #170: an opaque fill stores COLOR2's alpha, which is zero" {
    const out = reset_style.shade(0xFF00FF00, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), blend.part(out, blend.channel.alpha_shift));
}

test "WRITEALPHA 00 takes COLOR2's alpha and none of its colour" {
    const out = reset_style.shade(0xFF00FF00, 0x8012_3456, 0);
    try std.testing.expectEqual(@as(u32, 0x8000FF00), out);
}

test "WRITEALPHA 01 stores the source alpha" {
    const style = blend.Style.decode(@as(u32, 1) << blend.control2.write_alpha_shift);
    try std.testing.expectEqual(@as(u32, 0x80), style.alpha(0x80, 0x11, 0));
}

test "WRITEALPHA 10 forces zero and 11 keeps the framebuffer's alpha" {
    const zero = blend.Style.decode(@as(u32, 2) << blend.control2.write_alpha_shift);
    const keep = blend.Style.decode(@as(u32, 3) << blend.control2.write_alpha_shift);
    try std.testing.expectEqual(@as(u32, 0), zero.alpha(0x80, 0x11, 0xFF00_0000));
    try std.testing.expectEqual(@as(u32, 0x11), keep.alpha(0x80, 0x11, 0xFF00_0000));
}

test "bench: source-over composites 0x80E04040 onto 0xFF202060 as 0xBF803050" {
    // BSF (source alpha) with BDF+BDI (1 - source alpha), and USEACB so the
    // alpha channel blends by the same shape.
    const word = blend.control2.src_factor | blend.control2.dst_factor |
        blend.control2.dst_invert | blend.control2.use_acb |
        blend.control2.alpha_src_factor | blend.control2.alpha_dst_factor |
        blend.control2.alpha_dst_invert;
    const out = blend.Style.decode(word).shade(0x80E04040, 0, 0xFF202060);
    try std.testing.expectEqual(@as(u32, 0xBF803050), out);
}

test "a factor is one, alpha, zero or one minus alpha" {
    const plain = blend.Factor{ .is_alpha = false, .invert = false };
    const inverted = blend.Factor{ .is_alpha = false, .invert = true };
    const alpha = blend.Factor{ .is_alpha = true, .invert = false };
    const complement = blend.Factor{ .is_alpha = true, .invert = true };
    try std.testing.expectEqual(@as(u32, 255), plain.numerator(0x40));
    try std.testing.expectEqual(@as(u32, 0), inverted.numerator(0x40));
    try std.testing.expectEqual(@as(u32, 0x40), alpha.numerator(0x40));
    try std.testing.expectEqual(@as(u32, 255 - 0x40), complement.numerator(0x40));
}

test "the mix rounds to nearest and saturates at one byte" {
    try std.testing.expectEqual(@as(u32, 0xFF), blend.mix(0xFF, 0xFF, 255, 255));
    try std.testing.expectEqual(@as(u32, 0x80), blend.mix(0xFF, 0, 128, 0));
}

test "WRITEFORMAT decodes across the split field, bit 8 plus bits 21:20" {
    const rgb565 = blend.Style.decode(@as(u32, 1) << blend.control2.format_low_shift);
    const high = blend.Style.decode(blend.control2.format_high);
    try std.testing.expectEqual(blend.Format.rgb565, rgb565.format);
    try std.testing.expectEqual(blend.Format.reserved4, high.format);
    try std.testing.expectEqual(@as(u32, 4), high.format.bytesPerPixel());
}

test "bytes per pixel follows the format" {
    try std.testing.expectEqual(@as(u32, 1), blend.Format.a8.bytesPerPixel());
    try std.testing.expectEqual(@as(u32, 2), blend.Format.rgb565.bytesPerPixel());
    try std.testing.expectEqual(@as(u32, 2), blend.Format.argb4444.bytesPerPixel());
    try std.testing.expectEqual(@as(u32, 4), blend.Format.argb8888.bytesPerPixel());
}

test "packing narrows to RGB565, ARGB4444 and A8" {
    const rgb565 = blend.Style.decode(@as(u32, 1) << blend.control2.format_low_shift);
    const argb4444 = blend.Style.decode(@as(u32, 3) << blend.control2.format_low_shift);
    const a8 = reset_style;
    try std.testing.expectEqual(@as(u32, 0xF800), rgb565.pack(0xFFFF_0000));
    try std.testing.expectEqual(@as(u32, 0xFF00), argb4444.pack(0xFFFF_0000));
    try std.testing.expectEqual(@as(u32, 0xFF), a8.pack(0xFF12_3456));
}

test "ARGB8888 passes through the pack unchanged" {
    const style = blend.Style.decode(@as(u32, 2) << blend.control2.format_low_shift);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), style.pack(0x1234_5678));
}

test "a pattern or texture source is flagged, and nothing else is" {
    try std.testing.expect(!reset_style.patterned);
    try std.testing.expect(!reset_style.textured);
    try std.testing.expect(blend.Style.decode(blend.control2.pattern_enable).patterned);
    try std.testing.expect(blend.Style.decode(blend.control2.texture_enable).textured);
}

test "USEACB blends the alpha channel instead of using the mux" {
    const word = blend.control2.use_acb | blend.control2.alpha_src_factor;
    const style = blend.Style.decode(word);
    // fSA = source alpha, fDA = 1: 0x80 * 0x80/255 + 0x10, rounded.
    try std.testing.expectEqual(@as(u32, 0x50), style.alpha(0x80, 0x10, 0));
}
