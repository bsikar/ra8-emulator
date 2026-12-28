//! The graphics layers' blend stage: which of the two layers reaches the
//! panel, where each one sits on it, and what happens where they overlap.
//!
//! Each graphics layer carries nine AB registers and a BASE colour past the
//! framebuffer descriptor (ra8_hal/regs/glcdc.zig, GR1 +0x1120..+0x114C, GR2 one
//! layer stride above). They decide the whole of what a viewer sees:
//!
//!   AB1  DISPSEL [1:0]  what this layer contributes: nothing, its own BASE
//!                       colour, its framebuffer, or its framebuffer blended
//!                       over whatever is under it
//!        GRCDISPON b4   a frame line drawn round the rectangle (not
//!                       modelled; it never gates the layer)
//!        ARCON    b12   the alpha rectangle narrows the blend further
//!   AB2  GRCVS [26:16] / GRCVW [10:0]   rectangle top edge and height
//!   AB3  GRCHS [26:16] / GRCHW [10:0]   rectangle left edge and width
//!   AB4  ARCVS / ARCVW                  alpha rectangle, vertically
//!   AB5  ARCHS / ARCHW                  alpha rectangle, horizontally
//!
//! The edges are counted the way the timing generator counts, from the
//! sync pulse's end: ra8_hal/glcdc.zig writes (h_back << 16) | fb_w into AB3 to
//! put a framebuffer at the panel's first column, so the panel origin is
//! the back porch TCON was given.
//!   AB6  ARCRATE [23:16] / ARCCOEF      fade rate and coefficient
//!   AB7  ARCDEF [23:16] the alpha applied where the pixel carries none
//!        CKON     b0    chroma keying on
//!   AB8  CKKR/CKKG/CKKB the key colour, matched against the source RGB
//!   AB9  CKA/CKR/CKG/CKB what a keyed pixel becomes instead
//!
//! dev models none of it. Its GLCDC snoops five descriptor offsets per layer
//! and picks GR1 whenever GR1.FLMRD is set, GR2 otherwise, so a layer the
//! driver deliberately hid (DISPSEL = 0) is still reported as the picture, a
//! second layer over the first is never in the witness at all, and a layer
//! positioned at a corner of the panel is reported as though it covered the
//! whole of it.

const std = @import("std");

/// AB register offsets inside one graphics layer, from the layer's base.
pub const off = struct {
    pub const ab1: u32 = 0x20;
    pub const ab2: u32 = 0x24;
    pub const ab3: u32 = 0x28;
    pub const ab4: u32 = 0x2C;
    pub const ab5: u32 = 0x30;
    pub const ab6: u32 = 0x34;
    pub const ab7: u32 = 0x38;
    pub const ab8: u32 = 0x3C;
    pub const ab9: u32 = 0x40;
    /// BASE: the colour the layer shows where it has no framebuffer pixel.
    pub const base: u32 = 0x4C;
};

/// Field positions the blend stage reads out of those registers.
pub const field = struct {
    const dispsel: u32 = 0x3;
    pub const grcdispon: u32 = 1 << 4;
    const arcon: u32 = 1 << 12;
    /// A position and size pair: start in [26:16], size in [10:0].
    pub const start_shift: u5 = 16;
    pub const size_mask: u32 = 0x7FF;
    pub const start_mask: u32 = 0x7FF;
    /// AB7.ARCDEF, the alpha a pixel gets when its format carries none.
    pub const arcdef_shift: u5 = 16;
    const arcdef_mask: u32 = 0xFF;
    /// AB7.CKON.
    const ckon: u32 = 1 << 0;
    /// AB8 and AB9 carry colour channels in the usual ARGB byte order.
    pub const rgb_mask: u32 = 0x00FF_FFFF;
};

/// AB1.DISPSEL: what this layer puts on the panel. The codes are the ones
/// ra8_hal/glcdc_layer.zig writes by name (ra8_glcdc_dispsel_below = 1,
/// ra8_glcdc_dispsel_above = 2, and 3 where it calls FSP's
/// BLEND_ON_LOWER_LAYER).
pub const Display = enum(u2) {
    /// The background screen colour. The in-tree driver never selects it.
    background = 0,
    /// Transparent: this layer stands aside and the layer below shows.
    transparent = 1,
    /// This layer's framebuffer, displayed as it is, no blending.
    shown = 2,
    /// This layer's framebuffer blended onto the layer below it by alpha.
    blended = 3,
};

/// A rectangle on the panel, in pixels.
pub const Rect = struct {
    left: u32 = 0,
    top: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,

    /// Whether a panel coordinate falls inside. A zero-sized rectangle
    /// covers nothing, which is what an unprogrammed AB2/AB3 pair means.
    pub fn covers(self: Rect, column: u32, row: u32) bool {
        if (self.width == 0 or self.height == 0) return false;
        return column >= self.left and column < self.left + self.width and
            row >= self.top and row < self.top + self.height;
    }

    /// The pair packed in one AB register: start in [26:16], size in [10:0].
    pub fn fromPair(vertical: u32, horizontal: u32) Rect {
        return .{
            .left = horizontal >> field.start_shift & field.start_mask,
            .top = vertical >> field.start_shift & field.start_mask,
            .width = horizontal & field.size_mask,
            .height = vertical & field.size_mask,
        };
    }

    /// The rectangle counted from the panel's first active pixel instead
    /// of from the sync pulse. Whatever part starts in the porch is lost.
    pub fn from(self: Rect, origin: Origin) Rect {
        return .{
            .left = self.left -| origin.left,
            .top = self.top -| origin.top,
            .width = self.width -| (origin.left -| self.left),
            .height = self.height -| (origin.top -| self.top),
        };
    }
};

/// Where the panel's first active pixel sits in the counter the AB
/// registers are written against: the horizontal and vertical back porch.
pub const Origin = struct {
    left: u32 = 0,
    top: u32 = 0,
};

/// One layer's blend configuration, latched as the driver programs it.
pub const Layer = struct {
    ab1: u32 = 0,
    ab2: u32 = 0,
    ab3: u32 = 0,
    ab4: u32 = 0,
    ab5: u32 = 0,
    ab7: u32 = 0,
    ab8: u32 = 0,
    ab9: u32 = 0,
    /// GRn_BASE, the layer's own background colour.
    base_colour: u32 = 0,
    /// The panel origin in AB coordinates, set by the GLCDC from TCON.
    origin: Origin = .{},
    /// Built by `implied`, so its rectangle already sits at the origin.
    implicit: bool = false,
    /// Pixels this layer handed to the panel.
    shown: u32 = 0,
    /// Pixels the chroma key replaced.
    keyed: u32 = 0,
    /// Pixels inside the rectangle that the blend dropped, alpha and all.
    hidden: u32 = 0,

    /// Take a write aimed at this layer's blend registers. False when the
    /// offset belongs to the descriptor instead, so the caller goes on.
    pub fn latch(self: *Layer, offset: u32, value: u32) bool {
        switch (offset) {
            off.ab1 => self.ab1 = value,
            off.ab2 => self.ab2 = value,
            off.ab3 => self.ab3 = value,
            off.ab4 => self.ab4 = value,
            off.ab5 => self.ab5 = value,
            off.ab7 => self.ab7 = value,
            off.ab8 => self.ab8 = value,
            off.ab9 => self.ab9 = value,
            off.base => self.base_colour = value,
            else => return false,
        }
        if (offset == off.ab2 or offset == off.ab3) self.implicit = false;
        return true;
    }

    pub fn display(self: *const Layer) Display {
        return @fromBackingInt(@intCast(self.ab1 & field.dispsel));
    }

    /// AB1.GRCDISPON: whether the rectangle's frame line is drawn. The
    /// in-tree driver never sets it and the layer shows either way.
    pub fn framed(self: *const Layer) bool {
        return self.ab1 & field.grcdispon != 0;
    }

    /// The rectangle the layer occupies on the panel.
    pub fn rect(self: *const Layer) Rect {
        return self.placed(self.ab2, self.ab3);
    }

    /// The alpha rectangle, which narrows the blend inside the layer's own
    /// rectangle. Only consulted when AB1.ARCON is set.
    fn alphaRect(self: *const Layer) Rect {
        return self.placed(self.ab4, self.ab5);
    }

    fn placed(self: *const Layer, vertical: u32, horizontal: u32) Rect {
        const raw = Rect.fromPair(vertical, horizontal);
        return if (self.implicit) raw else raw.from(self.origin);
    }

    fn alphaRectOn(self: *const Layer) bool {
        return self.ab1 & field.arcon != 0;
    }

    /// AB7.ARCDEF: the alpha a pixel is given when its format carries none,
    /// and the alpha the alpha rectangle applies.
    fn defaultAlpha(self: *const Layer) u32 {
        return self.ab7 >> field.arcdef_shift & field.arcdef_mask;
    }

    fn keyOn(self: *const Layer) bool {
        return self.ab7 & field.ckon != 0;
    }

    /// A keyed pixel's replacement, or null when the colour is not the key.
    fn keyReplace(self: *const Layer, colour: u32) ?u32 {
        if (!self.keyOn()) return null;
        if (colour & field.rgb_mask != self.ab8 & field.rgb_mask) return null;
        return self.ab9;
    }

    /// What this layer contributes at one panel coordinate, given the pixel
    /// its framebuffer holds there. Null means it contributes nothing and
    /// whatever is under it shows through.
    ///
    /// GRn_BASE is latched and reads back, and is deliberately not painted:
    /// outside its image rectangle the in-tree driver leaves a layer
    /// standing aside, and painting a plane colour there would blanket the
    /// layer below it.
    fn contribution(self: *Layer, colour: ?u32, column: u32, row: u32) ?u32 {
        return self.contributionIn(self.rect(), colour, column, row);
    }

    pub fn contributionIn(self: *Layer, area: Rect, colour: ?u32, column: u32, row: u32) ?u32 {
        if (!area.covers(column, row)) return null;
        const mode = self.display();
        if (mode == .background or mode == .transparent) {
            self.hidden += 1;
            return null;
        }
        const fetched = colour orelse return null;
        const keyed = self.keyReplace(fetched);
        if (keyed != null) self.keyed += 1;
        const shown = self.withAlpha(keyed orelse fetched, mode, column, row);
        if (shown >> 24 == 0) {
            self.hidden += 1;
            return null;
        }
        self.shown += 1;
        return shown;
    }

    /// The alpha the blend stage actually applies to one pixel: full where
    /// the layer is displayed rather than blended, the pixel's own alpha
    /// where it is blended, and ARCDEF where the alpha rectangle covers it
    /// or the format carries no alpha of its own.
    fn withAlpha(self: *const Layer, colour: u32, mode: Display, column: u32, row: u32) u32 {
        if (mode != .blended) return opaqueColour(colour);
        if (self.alphaRectOn() and self.alphaRect().covers(column, row)) {
            return colour & field.rgb_mask | self.defaultAlpha() << 24;
        }
        if (colour >> 24 != 0) return colour;
        return colour & field.rgb_mask | self.defaultAlpha() << 24;
    }

    pub fn quiet(self: *const Layer) bool {
        return self.ab1 == 0 and self.ab2 == 0 and self.ab3 == 0 and self.base_colour == 0;
    }
};

/// The blend stage a layer with no AB register ever written implies: driven,
/// displayed rather than blended, over the whole of its framebuffer at the
/// panel's origin. No in-tree app is obliged to program the AB registers,
/// and one that does not still expects its framebuffer on the panel.
pub fn implied(width: u32, height: u32) Layer {
    return .{
        .ab1 = field.grcdispon | @backingInt(Display.shown),
        .ab2 = height & field.size_mask,
        .ab3 = width & field.size_mask,
        .implicit = true,
    };
}

/// Tell every layer where the panel's first active pixel sits, so a layer
/// the scan does not fetch still reports its rectangle on the panel.
pub fn placeAll(layers: []Layer, origin: Origin) void {
    for (layers) |*layer| {
        layer.origin = origin;
    }
}

/// The same colour, fully opaque.
pub fn opaqueColour(colour: u32) u32 {
    return colour & field.rgb_mask | 0xFF00_0000;
}

/// Source-over: `top` composited onto `bottom` by the top pixel's alpha.
/// Both are ARGB8888 and the result is opaque, because the panel is.
pub fn over(top: u32, bottom: u32) u32 {
    const alpha = top >> 24;
    if (alpha == 0) return bottom;
    if (alpha == 0xFF) return opaqueColour(top);
    const inv = 255 - alpha;
    const rb = (top & 0x00FF_00FF) * alpha + (bottom & 0x00FF_00FF) * inv + 0x007F_007F;
    const rb_out = ((rb + 0x0001_0001 + ((rb >> 8) & 0x00FF_00FF)) >> 8) & 0x00FF_00FF;
    const g = ((top >> 8) & 0xFF) * alpha + ((bottom >> 8) & 0xFF) * inv + 127;
    const g_out = (g + 1 + (g >> 8)) >> 8;
    return 0xFF00_0000 | rb_out | (g_out << 8);
}

const blend = @This();

fn test_layer() blend.Layer {
    var stage = blend.Layer{};
    // Driven, displayed, a 4x4 rectangle at the panel origin.
    stage.ab1 = blend.field.grcdispon | @backingInt(blend.Display.shown);
    stage.ab2 = 4;
    stage.ab3 = 4;
    return stage;
}

test "a size and position pair unpacks into a rectangle" {
    const rect = blend.Rect.fromPair(
        (3 << blend.field.start_shift) | 10,
        (5 << blend.field.start_shift) | 20,
    );
    try std.testing.expectEqual(@as(u32, 5), rect.left);
    try std.testing.expectEqual(@as(u32, 3), rect.top);
    try std.testing.expectEqual(@as(u32, 20), rect.width);
    try std.testing.expectEqual(@as(u32, 10), rect.height);
}

test "a zero-sized rectangle covers nothing" {
    const rect = blend.Rect{ .left = 0, .top = 0, .width = 0, .height = 4 };
    try std.testing.expect(!rect.covers(0, 0));
}

test "a rectangle covers its own span and stops at the edge" {
    const rect = blend.Rect{ .left = 2, .top = 1, .width = 3, .height = 2 };
    try std.testing.expect(rect.covers(2, 1));
    try std.testing.expect(rect.covers(4, 2));
    try std.testing.expect(!rect.covers(5, 2));
    try std.testing.expect(!rect.covers(4, 3));
    try std.testing.expect(!rect.covers(1, 1));
}

test "AB1 decodes into the display mode the driver wrote" {
    var stage = blend.Layer{};
    stage.ab1 = 3;
    try std.testing.expectEqual(blend.Display.blended, stage.display());
    stage.ab1 = 1;
    try std.testing.expectEqual(blend.Display.transparent, stage.display());
    stage.ab1 = 2 | blend.field.grcdispon;
    try std.testing.expectEqual(blend.Display.shown, stage.display());
    try std.testing.expect(stage.framed());
}

test "a layer with no frame line still shows: GRCDISPON never gates it" {
    var stage = test_layer();
    stage.ab1 &= ~blend.field.grcdispon;
    try std.testing.expectEqual(@as(?u32, 0xFF00_FF00), stage.contribution(0xFF00_FF00, 0, 0));
}

test "ARCDEF sits in AB7 [23:16], where ra8_hal/glcdc_layer.zig writes it" {
    var stage = test_layer();
    stage.ab7 = 0x80 << 16;
    try std.testing.expectEqual(@as(u32, 0x80), stage.defaultAlpha());
}

test "a transparent layer stands aside and the miss is counted" {
    var stage = test_layer();
    stage.ab1 = blend.field.grcdispon | @backingInt(blend.Display.transparent);
    try std.testing.expectEqual(@as(?u32, null), stage.contribution(0xFF00_FF00, 1, 1));
    try std.testing.expectEqual(@as(u32, 1), stage.hidden);
    try std.testing.expectEqual(@as(u32, 0), stage.shown);
}

test "outside its rectangle a layer contributes nothing at all" {
    var stage = test_layer();
    try std.testing.expectEqual(@as(?u32, null), stage.contribution(0xFF00_FF00, 9, 0));
    try std.testing.expectEqual(@as(u32, 0), stage.hidden);
}

test "a displayed layer hands back its pixel fully opaque" {
    var stage = test_layer();
    const shown = stage.contribution(0x0012_3456, 0, 0).?;
    try std.testing.expectEqual(@as(u32, 0xFF12_3456), shown);
    try std.testing.expectEqual(@as(u32, 1), stage.shown);
}

test "a blended layer keeps the alpha its own pixel carries" {
    var stage = test_layer();
    stage.ab1 = blend.field.grcdispon | @backingInt(blend.Display.blended);
    const shown = stage.contribution(0x8012_3456, 0, 0).?;
    try std.testing.expectEqual(@as(u32, 0x8012_3456), shown);
}

test "a blended pixel with no alpha of its own takes ARCDEF" {
    var stage = test_layer();
    stage.ab1 = blend.field.grcdispon | @backingInt(blend.Display.blended);
    stage.ab7 = 0x40 << blend.field.arcdef_shift;
    const shown = stage.contribution(0x0012_3456, 0, 0).?;
    try std.testing.expectEqual(@as(u32, 0x4012_3456), shown);
}

test "a fully transparent blended pixel drops out and is counted hidden" {
    var stage = test_layer();
    stage.ab1 = blend.field.grcdispon | @backingInt(blend.Display.blended);
    try std.testing.expectEqual(@as(?u32, null), stage.contribution(0x0012_3456, 0, 0));
    try std.testing.expectEqual(@as(u32, 1), stage.hidden);
}

test "the alpha rectangle applies ARCDEF where it covers, and only there" {
    var stage = test_layer();
    stage.ab1 = blend.field.grcdispon | blend.field.arcon | @backingInt(blend.Display.blended);
    stage.ab7 = 0x20 << blend.field.arcdef_shift;
    // A 1x1 alpha rectangle at the origin.
    stage.ab4 = 1;
    stage.ab5 = 1;
    try std.testing.expectEqual(@as(u32, 0x2012_3456), stage.contribution(0xFF12_3456, 0, 0).?);
    try std.testing.expectEqual(@as(u32, 0xFF12_3456), stage.contribution(0xFF12_3456, 1, 1).?);
}

test "a keyed pixel becomes the replacement colour and is counted" {
    var stage = test_layer();
    stage.ab7 = blend.field.ckon;
    stage.ab8 = 0x0012_3456;
    stage.ab9 = 0xFFAA_BBCC;
    try std.testing.expectEqual(@as(u32, 0xFFAA_BBCC), stage.contribution(0xFF12_3456, 0, 0).?);
    try std.testing.expectEqual(@as(u32, 1), stage.keyed);
    // A colour that is not the key is left alone.
    try std.testing.expectEqual(@as(u32, 0xFF99_9999), stage.contribution(0x0099_9999, 1, 0).?);
    try std.testing.expectEqual(@as(u32, 1), stage.keyed);
}

test "chroma keying off leaves the key colour alone" {
    var stage = test_layer();
    stage.ab8 = 0x0012_3456;
    stage.ab9 = 0xFFAA_BBCC;
    try std.testing.expectEqual(@as(u32, 0xFF12_3456), stage.contribution(0xFF12_3456, 0, 0).?);
    try std.testing.expectEqual(@as(u32, 0), stage.keyed);
}

test "a write lands in the blend register it names, and nowhere else" {
    var stage = blend.Layer{};
    try std.testing.expect(stage.latch(blend.off.ab1, 0x1234));
    try std.testing.expect(stage.latch(blend.off.base, 0x00FF_0000));
    try std.testing.expect(!stage.latch(0x0C, 0xDEAD));
    try std.testing.expectEqual(@as(u32, 0x1234), stage.ab1);
    try std.testing.expectEqual(@as(u32, 0x00FF_0000), stage.base_colour);
}

test "an unprogrammed blend stage is quiet, and the implied one is not" {
    const stage = blend.Layer{};
    try std.testing.expect(stage.quiet());
    const default = blend.implied(480, 272);
    try std.testing.expect(!default.quiet());
    try std.testing.expect(default.framed());
    try std.testing.expectEqual(blend.Display.shown, default.display());
    try std.testing.expectEqual(@as(u32, 480), default.rect().width);
    try std.testing.expectEqual(@as(u32, 272), default.rect().height);
}

test "source-over leaves an opaque top, an empty top, and blends between" {
    try std.testing.expectEqual(@as(u32, 0xFF11_2233), blend.over(0xFF11_2233, 0xFF00_0000));
    try std.testing.expectEqual(@as(u32, 0xFF44_5566), blend.over(0x0011_2233, 0xFF44_5566));
    // Half of white over black is mid grey, and the result is opaque.
    const mixed = blend.over(0x80FF_FFFF, 0xFF00_0000);
    try std.testing.expectEqual(@as(u32, 0xFF), mixed >> 24);
    try std.testing.expectEqual(@as(u32, 0x80), mixed & 0xFF);
}

test "glcdc_render's GR1 writes put a 512x512 layer at the panel origin" {
    // ra8_hal/glcdc.zig: AB3 = (h_back << 16) | fb_w, AB2 = (v_back << 16) | fb_h,
    // with the panel's back porches 160 and 23.
    var stage = test_layer();
    stage.ab3 = (160 << blend.field.start_shift) | 512;
    stage.ab2 = (23 << blend.field.start_shift) | 512;
    stage.origin = .{ .left = 160, .top = 23 };
    const rect = stage.rect();
    try std.testing.expectEqual(blend.Rect{ .left = 0, .top = 0, .width = 512, .height = 512 }, rect);
    try std.testing.expect(stage.rect().covers(511, 511));
    try std.testing.expect(!stage.rect().covers(512, 0));
}

test "a layer moved right sits past the origin by the difference" {
    var stage = test_layer();
    stage.ab3 = (224 << blend.field.start_shift) | 320;
    stage.ab2 = (55 << blend.field.start_shift) | 240;
    stage.origin = .{ .left = 160, .top = 23 };
    const rect = stage.rect();
    try std.testing.expectEqual(blend.Rect{ .left = 64, .top = 32, .width = 320, .height = 240 }, rect);
}

test "the part of a rectangle that starts in the porch is lost" {
    const rect = blend.Rect.fromPair(10 << blend.field.start_shift | 8, 100 << blend.field.start_shift | 50);
    const placed = rect.from(.{ .left = 120, .top = 12 });
    try std.testing.expectEqual(blend.Rect{ .left = 0, .top = 0, .width = 30, .height = 6 }, placed);
}

test "the implied stage ignores the origin until the driver positions it" {
    var stage = blend.implied(480, 272);
    stage.origin = .{ .left = 160, .top = 23 };
    try std.testing.expectEqual(blend.Rect{ .left = 0, .top = 0, .width = 480, .height = 272 }, stage.rect());
    _ = stage.latch(blend.off.ab3, (170 << blend.field.start_shift) | 480);
    try std.testing.expect(!stage.implicit);
    try std.testing.expectEqual(@as(u32, 10), stage.rect().left);
}

test "placeAll gives every layer the same origin" {
    var layers = [_]blend.Layer{ .{}, .{} };
    blend.placeAll(&layers, .{ .left = 160, .top = 23 });
    try std.testing.expectEqual(@as(u32, 160), layers[1].origin.left);
    try std.testing.expectEqual(@as(u32, 23), layers[0].origin.top);
}

test "SWAR over matches exact reference division across alpha and channel combinations" {
    const samples = [_]u32{ 0, 1, 2, 17, 63, 127, 128, 191, 253, 254, 255 };
    var alpha: u32 = 0;
    while (alpha <= 255) : (alpha += 1) {
        for (samples) |r_top| {
            for (samples) |r_bot| {
                const g_top = 255 - r_top;
                const g_bot = r_bot ^ 0x55;
                const b_top = r_bot;
                const b_bot = 255 - r_top;
                const top = (alpha << 24) | (r_top << 16) | (g_top << 8) | b_top;
                const bot = 0xFF00_0000 | (r_bot << 16) | (g_bot << 8) | b_bot;
                var want: u32 = 0xFF00_0000;
                if (alpha == 0) {
                    want = bot;
                } else if (alpha == 255) {
                    want = blend.opaqueColour(top);
                } else {
                    for ([_]u5{ 0, 8, 16 }) |shift| {
                        const a = (top >> shift) & 0xFF;
                        const b = (bot >> shift) & 0xFF;
                        const mixed = (a * alpha + b * (255 - alpha) + 127) / 255;
                        want |= @as(u32, @min(mixed, 0xFF)) << shift;
                    }
                }
                try std.testing.expectEqual(want, blend.over(top, bot));
            }
        }
    }
}
