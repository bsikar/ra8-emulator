//! The GLCDC output stage: what the composited panel looks like on the pins.
//!
//! A pixel leaving the mixer is not what the panel receives. The output
//! block corrects it through the gamma curves, scales it by CONTRAST,
//! offsets it by BRIGHT, then narrows it to the bus the panel is wired for:
//! RGB888, RGB666 or RGB565 (OUT_SET.FORMAT, HUM Ch 63 p 3744). Dropping
//! those low bits is the part a driver notices, which is why PDTHA.SEL can
//! dither instead of truncating.
//!
//! dev models none of this window: it hashes the composite and calls it the
//! panel, so an app that dithers down to a 16-bit panel and one that drives
//! a full 24-bit bus produce the same witness.
//!
//! OUT_SET, OUT_PDTHA, BRIGHT1/2 and CONTRAST are shadow registers: they
//! reach the output stage when OUT_VLATCH.VEN is written, which is step 4 of
//! the driver's own bring-up. A stage programmed and never latched still
//! shows the old picture, and that is counted here rather than smoothed over.
const std = @import("std");

const gam = @import("gamma.zig");

const chip_root = @import("../../root.zig");

/// The frame boundary a viewer installs on the stage (RA8EMU-573).
pub const vsync = @import("vsync.zig");

/// Register byte offsets inside the GLCDC window.
pub const off = struct {
    pub const vlatch: u32 = 0x13C0;
    pub const set: u32 = 0x13C4;
    pub const bright1: u32 = 0x13C8;
    pub const bright2: u32 = 0x13CC;
    pub const contrast: u32 = 0x13D0;
    pub const pdtha: u32 = 0x13D4;
    pub const gamsw: u32 = 0x13D8;
    pub const clkphase: u32 = 0x13E4;
};

/// Field positions the driver writes through.
pub const field = struct {
    /// VLATCH.VEN: commit the shadows.
    const ven: u32 = 0x1;
    /// OUT_SET.FORMAT [13:12].
    pub const format_shift: u5 = 12;
    pub const format_mask: u32 = 0x3;
    /// PDTHA.SEL [9:8] and PDTHA.FORM [17:16].
    const dither_shift: u5 = 8;
    pub const dither_mask: u32 = 0x3;
    pub const dither_format_shift: u5 = 16;
    /// PDTHA pattern cells PA/PB/PC/PD, two bits each from bit 0.
    const pattern_mask: u32 = 0x3;
    const pattern_step: u5 = 2;
    /// GAMSW.GAMON.
    const gamon: u32 = 0x1;
    /// One channel's brightness offset or contrast gain.
    const channel_mask: u32 = 0x3FF;
    pub const green_shift: u5 = 16;
    const blue_shift: u5 = 8;
    /// The driver's identity settings: mid-scale offset, unity gain.
    const bright_mid: u32 = 512;
    const contrast_unity: u32 = 128;
};

/// OUT_SET.FORMAT: how wide the panel bus is.
pub const Format = enum(u2) {
    rgb888 = 0,
    rgb666 = 1,
    rgb565 = 2,
    reserved = 3,

    /// Bits the panel keeps, red, green, blue.
    pub fn depth(self: Format) [3]u4 {
        return switch (self) {
            .rgb888, .reserved => .{ 8, 8, 8 },
            .rgb666 => .{ 6, 6, 6 },
            .rgb565 => .{ 5, 6, 5 },
        };
    }

    /// Whether any bit is dropped on the way out.
    fn narrows(self: Format) bool {
        for (self.depth()) |bits| {
            if (bits < 8) return true;
        }
        return false;
    }
};

/// PDTHA.SEL: what happens to the bits the bus cannot carry.
const Dither = enum(u2) {
    off = 0,
    reserved = 1,
    truncate = 2,
    pattern = 3,
};

/// The four shadowed registers, as the stage reads them.
const Shadow = struct {
    set: u32 = 0,
    bright1: u32 = field.bright_mid,
    bright2: u32 = field.bright_mid << field.green_shift | field.bright_mid,
    contrast: u32 = field.contrast_unity << field.green_shift |
        field.contrast_unity << field.blue_shift | field.contrast_unity,
    pdtha: u32 = 0,

    pub fn format(self: Shadow) Format {
        return @fromBackingInt(@intCast(self.set >> field.format_shift & field.format_mask));
    }

    pub fn dither(self: Shadow) Dither {
        return @fromBackingInt(@intCast(self.pdtha >> field.dither_shift & field.dither_mask));
    }

    /// The 2x2 cell added before the bits are dropped, in output steps.
    pub fn cell(self: Shadow, column: u32, row: u32) u32 {
        const index: u5 = @intCast((row & 1) * 2 + (column & 1));
        return self.pdtha >> index * field.pattern_step & field.pattern_mask;
    }

    /// BRIGHT offsets, red green blue, signed around mid-scale.
    fn brightness(self: Shadow) [3]i32 {
        const mid: i32 = @intCast(field.bright_mid);
        return .{
            @as(i32, @intCast(self.bright2 & field.channel_mask)) - mid,
            @as(i32, @intCast(self.bright1 & field.channel_mask)) - mid,
            @as(i32, @intCast(self.bright2 >> field.green_shift & field.channel_mask)) - mid,
        };
    }

    /// CONTRAST gains, red green blue, in 1/128 units.
    fn contrasts(self: Shadow) [3]u32 {
        return .{
            self.contrast & 0xFF,
            self.contrast >> field.green_shift & 0xFF,
            self.contrast >> field.blue_shift & 0xFF,
        };
    }
};

/// A host-side copy of what leaves the stage, row-major, for the board view
/// (RA8EMU-73). Null unless a frame is being saved, so other runs are unchanged.
pub const Capture = struct {
    pixels: []u32,
    width: u32,
    height: u32,

    /// Keep one pixel; anything outside the buffer is dropped.
    pub fn put(self: Capture, column: u32, row: u32, colour: u32) void {
        if (column >= self.width or row >= self.height) return;
        const idx = @as(usize, row) * self.width + column;
        if (idx >= self.pixels.len) return;
        self.pixels[idx] = colour;
    }
};

/// The output stage: the shadows, what was latched into the live copy, the
/// gamma curves, and what the pixels did on the way through.
pub const Stage = struct {
    shadow: Shadow = .{},
    live: Shadow = .{},
    gamma: [gam.geometry.channels]gam.Channel = @splat(.{}),
    /// GAMSW.GAMON, which is not shadowed.
    gamma_on: bool = false,
    /// Writes into the window.
    writes: u32 = 0,
    /// VLATCH.VEN commits.
    commits: u32 = 0,
    /// Pixels that went through the stage.
    pixels: u32 = 0,
    /// Pixels a gamma curve moved.
    corrected: u32 = 0,
    /// Pixels the dither pattern moved.
    dithered: u32 = 0,
    /// Pixels a bit was dropped from on the way to the bus.
    narrowed: u32 = 0,
    /// Pixels brightness or contrast pinned at an end of the range.
    clipped: u32 = 0,
    /// Where the pixels are copied while a frame is saved (RA8EMU-73).
    capture: ?Capture = null,
    /// Set only while a viewer wants every frame scanned during the run.
    vsync: ?vsync.Vsync = null,

    pub fn quiet(self: *const Stage) bool {
        return self.writes == 0 and self.pixels == 0;
    }

    /// Whether a shadow was written that VLATCH has not committed. This is
    /// the honest answer to "why is the panel still the old colour".
    pub fn pending(self: *const Stage) bool {
        const a = self.shadow;
        const b = self.live;
        return a.set != b.set or a.bright1 != b.bright1 or a.bright2 != b.bright2 or
            a.contrast != b.contrast or a.pdtha != b.pdtha;
    }

    /// Take a write. True when the offset belonged to this stage.
    pub fn latch(self: *Stage, offset: u32, value: u32) bool {
        if (gam.slotOf(offset)) |slot| {
            self.gamma[slot.channel].latch(slot, value);
            self.writes +%= 1;
            return true;
        }
        switch (offset) {
            off.vlatch => if (value & field.ven != 0) self.commit(),
            off.set => self.shadow.set = value,
            off.bright1 => self.shadow.bright1 = value,
            off.bright2 => self.shadow.bright2 = value,
            off.contrast => self.shadow.contrast = value,
            off.pdtha => self.shadow.pdtha = value,
            off.gamsw => self.gamma_on = value & field.gamon != 0,
            off.clkphase => {},
            else => return false,
        }
        self.writes +%= 1;
        return true;
    }

    /// VLATCH.VEN: the shadows become what the panel is driven from.
    pub fn commit(self: *Stage) void {
        self.live = self.shadow;
        self.commits +%= 1;
    }

    /// Whether the stage leaves every RGB888 pixel untouched.
    pub fn passthrough(self: *const Stage) bool {
        return !self.gamma_on and
            self.live.format() == .rgb888 and
            self.live.bright1 == field.bright_mid and
            self.live.bright2 == (field.bright_mid << field.green_shift | field.bright_mid) and
            self.live.contrast == (field.contrast_unity << field.green_shift |
                field.contrast_unity << field.blue_shift | field.contrast_unity);
    }

    /// Put one composited ARGB8888 pixel on the bus.
    pub fn apply(self: *Stage, colour: u32, column: u32, row: u32) u32 {
        self.pixels +%= 1;
        if (self.passthrough()) {
            if (self.capture) |grab| grab.put(column, row, colour);
            return colour;
        }
        const depth = self.live.format().depth();
        const bright = self.live.brightness();
        const gains = self.live.contrasts();
        var result: u32 = colour & 0xFF00_0000;
        var moved = false;
        var dropped = false;
        var patterned = false;
        for (0..3) |index| {
            const shift: u5 = @intCast((2 - index) * 8);
            const source: u32 = colour >> shift & 0xFF;
            var sample = source << gam.field.depth_shift;
            if (self.gamma_on) sample = self.gamma[index].apply(sample);
            const scaled = self.scale(sample, gains[index], bright[index], &moved);
            const onto_bus = self.narrow(scaled, depth[index], column, row, &patterned);
            if (onto_bus != source) dropped = true;
            result |= onto_bus << shift;
        }
        if (self.gamma_on and !self.identity()) self.corrected +%= 1;
        if (moved) self.clipped +%= 1;
        if (patterned) self.dithered +%= 1;
        if (dropped and self.live.format().narrows()) self.narrowed +%= 1;
        if (self.capture) |grab| grab.put(column, row, result);
        return result;
    }

    /// Contrast then brightness, in the 10-bit pipeline, back to 8 bits.
    fn scale(self: *Stage, sample: u32, gain: u32, offset: i32, moved: *bool) u32 {
        _ = self;
        const wide: i32 = @intCast(sample * gain / field.contrast_unity);
        const shifted = wide + offset;
        if (shifted < 0 or shifted > @as(i32, @intCast(gam.field.full))) moved.* = true;
        const held: u32 = @intCast(@min(@max(shifted, 0), @as(i32, @intCast(gam.field.full))));
        return held >> gam.field.depth_shift;
    }

    /// Drop the bits the panel bus cannot carry, dithering first when the
    /// driver asked for a pattern.
    fn narrow(
        self: *Stage,
        sample: u32,
        bits: u4,
        column: u32,
        row: u32,
        patterned: *bool,
    ) u32 {
        if (bits >= 8) return sample;
        const step: u32 = @as(u32, 1) << @intCast(8 - @as(u32, bits));
        var value = sample;
        if (self.live.dither() == .pattern) {
            const added = self.live.cell(column, row) * step / 4;
            if (added != 0) patterned.* = true;
            value = @min(value + added, 0xFF);
        }
        return value / step * step;
    }

    /// Whether every gamma curve leaves its samples alone.
    fn identity(self: *const Stage) bool {
        for (self.gamma) |channel| {
            if (!channel.identity()) return false;
        }
        return true;
    }
};

/// Whether an offset in the GLCDC window belongs to the output stage.
pub fn owns(offset: u32) bool {
    if (gam.slotOf(offset) != null) return true;
    return switch (offset) {
        off.vlatch, off.set, off.bright1, off.bright2 => true,
        off.contrast, off.pdtha, off.gamsw, off.clkphase => true,
        else => false,
    };
}

const out = @This();

const test_gam = chip_root.periph.glcdc.gamma;

const white: u32 = 0xFF_FF_FF_FF;

const grey: u32 = 0xFF_80_80_80;

fn test_commit(stage: *out.Stage) void {
    _ = stage.latch(out.off.vlatch, out.field.ven);
}

fn setFormat(stage: *out.Stage, format: out.Format) void {
    const code: u32 = @backingInt(format);
    _ = stage.latch(out.off.set, code << out.field.format_shift);
    test_commit(stage);
}

test "the stage owns its own offsets and nothing else" {
    try std.testing.expect(out.owns(out.off.set));
    try std.testing.expect(out.owns(out.off.gamsw));
    try std.testing.expect(out.owns(0x1300));
    try std.testing.expect(!out.owns(0x1100));
    try std.testing.expect(!out.owns(0x1014));
}

test "a fresh stage is quiet and its defaults are identity" {
    var stage = out.Stage{};
    try std.testing.expect(stage.quiet());
    try std.testing.expectEqual(out.Format.rgb888, stage.live.format());
    try std.testing.expectEqual(grey, stage.apply(grey, 0, 0));
    try std.testing.expect(!stage.quiet());
}

test "a shadow write is pending until vlatch commits it" {
    var stage = out.Stage{};
    _ = stage.latch(out.off.set, @as(u32, @backingInt(out.Format.rgb565)) << out.field.format_shift);
    try std.testing.expect(stage.pending());
    // The panel is still driven from the old format.
    try std.testing.expectEqual(out.Format.rgb888, stage.live.format());
    test_commit(&stage);
    try std.testing.expect(!stage.pending());
    try std.testing.expectEqual(out.Format.rgb565, stage.live.format());
    try std.testing.expectEqual(@as(u32, 1), stage.commits);
}

test "a vlatch without ven commits nothing" {
    var stage = out.Stage{};
    _ = stage.latch(out.off.contrast, 0);
    _ = stage.latch(out.off.vlatch, 0);
    try std.testing.expect(stage.pending());
}

test "rgb565 drops the low bits of every channel" {
    var stage = out.Stage{};
    setFormat(&stage, out.Format.rgb565);
    const result = stage.apply(0xFF_1F_1F_1F, 0, 0);
    try std.testing.expectEqual(@as(u32, 0x18), result >> 16 & 0xFF);
    try std.testing.expectEqual(@as(u32, 0x1C), result >> 8 & 0xFF);
    try std.testing.expectEqual(@as(u32, 0x18), result & 0xFF);
    try std.testing.expectEqual(@as(u32, 1), stage.narrowed);
}

test "rgb666 keeps six bits per channel" {
    var stage = out.Stage{};
    setFormat(&stage, out.Format.rgb666);
    const result = stage.apply(0xFF_FF_FF_FF, 0, 0);
    try std.testing.expectEqual(@as(u32, 0xFC), result >> 16 & 0xFF);
}

test "rgb888 carries the pixel through untouched" {
    var stage = out.Stage{};
    setFormat(&stage, out.Format.rgb888);
    try std.testing.expectEqual(0xFF_12_34_56, stage.apply(0xFF_12_34_56, 0, 0));
    try std.testing.expectEqual(@as(u32, 0), stage.narrowed);
}

test "alpha is not an output channel and survives" {
    var stage = out.Stage{};
    setFormat(&stage, out.Format.rgb565);
    const result = stage.apply(0x7F_80_80_80, 3, 5);
    try std.testing.expectEqual(@as(u32, 0x7F), result >> 24);
}

test "the dither pattern moves pixels by their position" {
    var stage = out.Stage{};
    _ = stage.latch(out.off.set, @as(u32, @backingInt(out.Format.rgb565)) << out.field.format_shift);
    const sel: u32 = @as(u32, @backingInt(out.Dither.pattern)) << out.field.dither_shift;
    // PA=0, PB=3, PC=0, PD=3 across the 2x2 cell.
    _ = stage.latch(out.off.pdtha, sel | (3 << 2) | (3 << 6));
    test_commit(&stage);
    const even = stage.apply(0xFF_1E_1E_1E, 0, 0);
    const odd = stage.apply(0xFF_1E_1E_1E, 1, 0);
    try std.testing.expect(even != odd);
    try std.testing.expectEqual(@as(u32, 1), stage.dithered);
}

test "truncation does not dither" {
    var stage = out.Stage{};
    _ = stage.latch(out.off.set, @as(u32, @backingInt(out.Format.rgb565)) << out.field.format_shift);
    _ = stage.latch(out.off.pdtha, @as(u32, @backingInt(out.Dither.truncate)) << out.field.dither_shift);
    test_commit(&stage);
    _ = stage.apply(0xFF_10_10_10, 1, 1);
    try std.testing.expectEqual(@as(u32, 0), stage.dithered);
}

test "contrast below unity darkens the pixel" {
    var stage = out.Stage{};
    const half = out.field.contrast_unity / 2;
    _ = stage.latch(out.off.contrast, half << out.field.green_shift | half << out.field.blue_shift | half);
    test_commit(&stage);
    const result = stage.apply(grey, 0, 0);
    try std.testing.expectEqual(@as(u32, 0x40), result & 0xFF);
}

test "brightness above mid-scale lifts the pixel" {
    var stage = out.Stage{};
    const lift = out.field.bright_mid + 128;
    _ = stage.latch(out.off.bright1, lift);
    _ = stage.latch(out.off.bright2, lift << out.field.green_shift | lift);
    test_commit(&stage);
    const result = stage.apply(grey, 0, 0);
    try std.testing.expectEqual(@as(u32, 0xA0), result & 0xFF);
}

test "a pixel driven past white is counted as clipped" {
    var stage = out.Stage{};
    const lift = out.field.bright_mid + 400;
    _ = stage.latch(out.off.bright1, lift);
    _ = stage.latch(out.off.bright2, lift << out.field.green_shift | lift);
    test_commit(&stage);
    const result = stage.apply(white, 0, 0);
    try std.testing.expectEqual(@as(u32, 0xFF), result & 0xFF);
    try std.testing.expectEqual(@as(u32, 1), stage.clipped);
}

test "the brightness fields are read per channel" {
    var stage = out.Stage{};
    _ = stage.latch(out.off.bright1, out.field.bright_mid + 4);
    _ = stage.latch(out.off.bright2, (out.field.bright_mid + 8) << out.field.green_shift |
        (out.field.bright_mid + 12));
    test_commit(&stage);
    const offsets = stage.live.brightness();
    try std.testing.expectEqual(@as(i32, 12), offsets[0]);
    try std.testing.expectEqual(@as(i32, 4), offsets[1]);
    try std.testing.expectEqual(@as(i32, 8), offsets[2]);
}

test "gamon with no table programmed leaves the pixel alone" {
    var stage = out.Stage{};
    _ = stage.latch(out.off.gamsw, out.field.gamon);
    try std.testing.expect(stage.gamma_on);
    try std.testing.expectEqual(grey, stage.apply(grey, 0, 0));
    try std.testing.expectEqual(@as(u32, 0), stage.corrected);
}

test "a programmed gamma curve corrects the pixel" {
    var stage = out.Stage{};
    var index: u32 = 0;
    while (index < test_gam.geometry.registers) : (index += 1) {
        const half = test_gam.field.unity / 2;
        _ = stage.latch(0x1300 + index * 4, half << test_gam.field.gain_shift | half);
    }
    _ = stage.latch(out.off.gamsw, out.field.gamon);
    const result = stage.apply(grey, 0, 0);
    try std.testing.expectEqual(@as(u32, 0x40), result >> 16 & 0xFF);
    // Green and blue were not programmed, so they pass through.
    try std.testing.expectEqual(@as(u32, 0x80), result >> 8 & 0xFF);
    try std.testing.expectEqual(@as(u32, 1), stage.corrected);
}

test "a gamma write reaches the channel its offset names" {
    var stage = out.Stage{};
    _ = stage.latch(0x1380 + test_gam.geometry.area_base, 0x0010_0020);
    try std.testing.expect(stage.gamma[2].programmed);
    try std.testing.expect(!stage.gamma[0].programmed);
}

test "gamsw is not shadowed, so it needs no vlatch" {
    var stage = out.Stage{};
    _ = stage.latch(out.off.gamsw, out.field.gamon);
    try std.testing.expect(!stage.pending());
    try std.testing.expect(stage.gamma_on);
}

test "clkphase is taken and changes nothing about a pixel" {
    var stage = out.Stage{};
    try std.testing.expect(stage.latch(out.off.clkphase, 0));
    try std.testing.expectEqual(grey, stage.apply(grey, 0, 0));
}

test "an offset the stage does not own is refused" {
    var stage = out.Stage{};
    try std.testing.expect(!stage.latch(0x1100, 1));
    try std.testing.expectEqual(@as(u32, 0), stage.writes);
}

test "every pixel through the stage is counted" {
    var stage = out.Stage{};
    setFormat(&stage, out.Format.rgb565);
    _ = stage.apply(grey, 0, 0);
    _ = stage.apply(grey, 1, 0);
    try std.testing.expectEqual(@as(u32, 2), stage.pixels);
}

test "an armed capture keeps exactly what leaves the stage and drops what falls outside it" {
    var stage = out.Stage{};
    var pixels = @as([4]u32, @splat(0));
    stage.capture = .{ .pixels = &pixels, .width = 2, .height = 2 };
    const shown = stage.apply(grey, 1, 1);
    try std.testing.expectEqual(shown, pixels[3]);
    _ = stage.apply(white, 2, 0);
    _ = stage.apply(white, 0, 2);
    try std.testing.expectEqualSlices(u32, &[_]u32{ 0, 0, 0, shown }, &pixels);
    stage.capture = null;
    _ = stage.apply(white, 0, 0);
    try std.testing.expectEqual(@as(u32, 0), pixels[0]);
}

test {
    _ = vsync;
}

test "Capture.put drops pixels beyond backing slice length without panicking" {
    var buf: [2]u32 = .{ 0, 0 };
    const cap = Capture{ .pixels = &buf, .width = 4, .height = 4 };
    cap.put(1, 0, 0x1122_3344);
    cap.put(3, 3, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), buf[1]);
}
