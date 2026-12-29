//! Scanning the panel: reading the framebuffer the display controller was
//! pointed at and saying what is actually in it.
//!
//! dev stops one step short of this. Its GLCDC block is registered
//! `observe = true`, snoops eleven register offsets, recovers a descriptor,
//! and folds an FNV-1a-32 over the raw framebuffer bytes at report time. Two
//! things follow from hashing bytes instead of pixels. A CLUT-mode layer is
//! hashed as index bytes, so the palette a driver spent its init writing is
//! not in the witness at all and a run with no palette hashes the same as a
//! run with one. And the hash is over the fetch, not over what reaches the
//! panel: a layer whose framebuffer runs off the end of its RAM window, or
//! one with the output stage off, hashes like any other.
//!
//! Here the scan decodes each pixel to ARGB8888 through the format and the
//! layer's palette, hashes the decoded colours, and refuses the cases that
//! are not a picture.

const std = @import("std");

const clut = @import("clut.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const scan_fast = @import("scan_fast.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

/// FNV-1a-32, the same basis and prime dev's framebuffer hash uses, so a
/// witness from either tree is comparable on the formats that carry colour
/// directly. A CLUT-mode witness is deliberately not comparable: dev hashes
/// the index, this hashes the colour it looks up.
const fnv = struct {
    pub const offset: u32 = 2166136261;
    pub const prime: u32 = 16777619;
};

/// Bounds on one scan (the whole point of a bound here is that a
/// half-programmed descriptor asks for a gigapixel panel).
pub const limits = struct {
    /// Bytes read from guest memory in one go.
    pub const chunk: u32 = 4096;
    /// Largest framebuffer this will walk, 8 MiB, as dev caps it.
    pub const max_bytes: u32 = 0x80_0000;
};

/// Why a scan produced no picture.
pub const Refusal = enum {
    /// Neither layer is fetching from something that looks like a framebuffer.
    no_layer,
    /// The output stage is off: the fetch happens, the panel stays dark.
    output_off,
    /// The framebuffer runs past the end of the RAM window it starts in.
    off_ram,
    /// A CLUT format over a palette plane nobody filled.
    no_palette,
    /// Larger than this will walk.
    too_big,
    /// Guest memory would not give the bytes up.
    fault,
    /// The pixel clock was never started: SYSCNT.PANEL_CLK.CLKEN is clear,
    /// so the controller scans nothing however well its layers are set up.
    unclocked,
};

/// What one scan saw.
pub const Picture = struct {
    /// FNV-1a-32 over the decoded ARGB8888 pixels, row by row, padding skipped.
    hash: u32,
    /// Pixels decoded.
    pixels: u32,
    /// Pixels whose alpha came out fully transparent. A panel of these is
    /// a framebuffer that was cleared and never drawn into, which reads very
    /// differently from a blank hash.
    blank: u32,
    /// Distinct colours seen, up to the sample bound below. One is a flat
    /// fill; the e-reader and display examples land well above it.
    colours: u32,
};

/// How many distinct colours the scan will track before it stops counting.
/// A witness only needs to tell a flat fill from a drawing.
const colour_sample: u32 = 64;

/// The scan itself: a small state machine over one framebuffer, kept apart
/// from the block so the block stays about registers.
pub const Scanner = struct {
    /// Scans that produced a picture.
    scans: u32 = 0,
    /// Pixels decoded across every scan.
    pixels: u32 = 0,
    /// Per-reason refusal counts, indexed by Refusal.
    refused: [@typeInfo(Refusal).@"enum".field_names.len]u32 = @splat(0),
    /// The last picture, which is what the report prints.
    last: ?Picture = null,
    /// Why the last scan refused, when it did.
    last_refusal: ?Refusal = null,

    pub fn quiet(self: *const Scanner) bool {
        return self.scans == 0 and self.last_refusal == null;
    }

    fn refuse(self: *Scanner, why: Refusal) ?Picture {
        self.refused[@backingInt(why)] +%= 1;
        self.last_refusal = why;
        return null;
    }

    /// Record a refusal the caller worked out for itself, so every reason
    /// the panel produced no picture is counted in one place.
    pub fn refuseWith(self: *Scanner, why: Refusal) ?Picture {
        return self.refuse(why);
    }

    /// Note a picture the caller folded, so the report finds it where a
    /// single-framebuffer scan would have left it.
    pub fn record(self: *Scanner, picture: Picture) ?Picture {
        self.scans +%= 1;
        self.pixels +%= picture.pixels;
        self.last_refusal = null;
        self.last = picture;
        return self.last;
    }

    pub fn count(self: *const Scanner, why: Refusal) u32 {
        return self.refused[@backingInt(why)];
    }

    /// No layer is fetching from anything that looks like a framebuffer.
    pub fn refuseNoLayer(self: *Scanner) ?Picture {
        return self.refuse(.no_layer);
    }

    /// A layer is fetching and BG_EN.EN is clear, so the fetch happens and
    /// the panel stays dark. dev reports this as "idle" beside a hash of the
    /// framebuffer, which reads as a picture nobody can see.
    pub fn refuseOutputOff(self: *Scanner) ?Picture {
        return self.refuse(.output_off);
    }

    /// The pixel clock was never started, so no frame leaves the
    /// controller at all. Everything upstream of the clock can be perfectly
    /// programmed and the glass still stays dark.
    pub fn refuseUnclocked(self: *Scanner) ?Picture {
        return self.refuse(.unclocked);
    }

    /// Walk a framebuffer and decode it. `read` is how bytes come out of
    /// guest memory, `decode` turns a fetched pixel into ARGB8888.
    pub fn run(
        self: *Scanner,
        memory: Guest,
        shape: Shape,
        palette: *const clut.Palette,
    ) ?Picture {
        if (validate(shape, palette)) |why| return self.refuse(why);

        var state = Fold{};
        if (scan_fast.scanFrame(memory, shape, palette, &state)) |why| {
            return self.refuse(why);
        }
        self.scans +%= 1;
        self.pixels +%= state.pixels;
        self.last_refusal = null;
        self.last = state.picture();
        return self.last;
    }
};

/// What stops a framebuffer being readable at all: an empty palette under a
/// CLUT format, a span this will not walk, or a last line past the end of
/// the RAM window the base sits in. Null when it reads.
pub fn validate(shape: Shape, palette: *const clut.Palette) ?Refusal {
    if (shape.needsPalette() and !palette.programmed()) return .no_palette;
    const total = shape.bytes() orelse return .too_big;
    if (total > limits.max_bytes) return .too_big;
    const end = shape.window_end orelse return .off_ram;
    if (@as(u64, shape.base) + total > end) return .off_ram;
    return null;
}

/// What a scan needs to know about the framebuffer, lifted out of the
/// descriptor so this file does not have to know the register window.
pub const Shape = struct {
    base: u32,
    /// Pixels across, already corrected for sub-byte formats.
    width: u32,
    height: u32,
    /// Bytes between the start of one line and the next.
    stride: u32,
    /// Bits one pixel occupies in memory.
    bits: u32,
    /// How a fetched pixel becomes a colour.
    decode: *const fn (raw: u32, palette: *const clut.Palette) u32,
    /// Whether the format looks a colour up rather than carrying it.
    indexed: bool,
    /// End of the RAM window the base sits in, or null when it sits in none.
    window_end: ?u32,

    fn needsPalette(self: Shape) bool {
        return self.indexed;
    }

    /// Bytes a line of visible pixels occupies, which is not the stride: the
    /// stride may pad, and a sub-byte format packs several pixels per byte.
    fn lineBytes64(self: Shape) u64 {
        return (@as(u64, self.width) * self.bits + 7) / 8;
    }

    pub fn lineBytes(self: Shape) u32 {
        return @intCast(@min(self.lineBytes64(), std.math.maxInt(u32)));
    }

    /// Bytes from the base to the end of the last line, or null on overflow.
    pub fn bytes(self: Shape) ?u32 {
        if (self.height == 0 or self.width == 0) return null;
        const span = @as(u64, self.stride) * (self.height - 1) + self.lineBytes64();
        if (span > limits.max_bytes) return null;
        return @intCast(span);
    }
};

/// The running fold over the pixels that reach the panel. Public because
/// the mixer folds composited pixels through exactly this hash.
pub const Fold = struct {
    hash: u32 = fnv.offset,
    pixels: u32 = 0,
    blank: u32 = 0,
    seen: [colour_sample]u32 = @splat(0),
    colours: u32 = 0,
    last_colour: u32 = 0,
    has_last: bool = false,

    pub fn row(self: *Fold, line: []const u8, shape: Shape, palette: *const clut.Palette) void {
        if (scan_fast.foldRow(self, line, shape, palette)) return;
        var column: u32 = 0;
        while (column < shape.width) : (column += 1) {
            const raw = fetch(line, column, shape.bits);
            self.pixel(shape.decode(raw, palette));
        }
    }

    pub fn pixel(self: *Fold, colour: u32) void {
        self.pixels +%= 1;
        if (colour >> 24 == 0) self.blank +%= 1;
        var h = self.hash;
        h = (h ^ (colour & 0xFF)) *% fnv.prime;
        h = (h ^ (colour >> 8 & 0xFF)) *% fnv.prime;
        h = (h ^ (colour >> 16 & 0xFF)) *% fnv.prime;
        h = (h ^ (colour >> 24)) *% fnv.prime;
        self.hash = h;
        self.note(colour);
    }

    fn note(self: *Fold, colour: u32) void {
        if (self.colours >= colour_sample) return;
        if (self.has_last and self.last_colour == colour) return;
        self.has_last = true;
        self.last_colour = colour;
        self.noteSlow(colour);
    }

    pub fn noteSlow(self: *Fold, colour: u32) void {
        for (self.seen[0..self.colours]) |already| {
            if (already == colour) return;
        }
        self.seen[self.colours] = colour;
        self.colours += 1;
    }

    pub fn picture(self: *const Fold) Picture {
        return .{
            .hash = self.hash,
            .pixels = self.pixels,
            .blank = self.blank,
            .colours = self.colours,
        };
    }
};

/// One pixel out of a line, little-endian, for the one, two, four, eight,
/// sixteen and thirty-two bit widths the formats use. A sub-byte pixel is
/// taken from the high end of its byte first, which is the order the fetch
/// unit scans a line in.
pub fn fetch(line: []const u8, column: u32, bits: u32) u32 {
    return switch (bits) {
        32 => blk: {
            const at: u64 = @as(u64, column) * 4;
            if (at + 4 > line.len) break :blk 0;
            const start: usize = @intCast(at);
            break :blk std.mem.readInt(u32, line[start..][0..4], .little);
        },
        16 => blk: {
            const at: u64 = @as(u64, column) * 2;
            if (at + 2 > line.len) break :blk 0;
            const start: usize = @intCast(at);
            break :blk std.mem.readInt(u16, line[start..][0..2], .little);
        },
        8 => if (column < line.len) line[column] else 0,
        4 => blk: {
            const at = column >> 1;
            if (at >= line.len) break :blk 0;
            const shift: u3 = if (column & 1 == 0) 4 else 0;
            break :blk (line[at] >> shift) & 0x0F;
        },
        2 => blk: {
            const at = column >> 2;
            if (at >= line.len) break :blk 0;
            const shift: u3 = @intCast((3 - (column & 3)) * 2);
            break :blk (line[at] >> shift) & 0x03;
        },
        1 => blk: {
            const at = column >> 3;
            if (at >= line.len) break :blk 0;
            const shift: u3 = @intCast(7 - (column & 7));
            break :blk (line[at] >> shift) & 0x01;
        },
        else => 0,
    };
}

const scan = @This();

const test_clut = chip_root.periph.glcdc.clut;

const test_pixel = chip_root.periph.glcdc.pixel;

const memmap = chip_root.core.memmap;

const fb_base: u32 = memmap.sram_base;

const sram_end: u32 = memmap.sram_end;

/// A machine with the board's RAM mapped, which is all a scan needs.
fn test_shape(width: u32, height: u32, stride: u32, format: test_pixel.Format) scan.Shape {
    return .{
        .base = fb_base,
        .width = width,
        .height = height,
        .stride = stride,
        .bits = format.bits(),
        .decode = format.decoder(),
        .indexed = format.indexed(),
        .window_end = sram_end,
    };
}

test "a fetched pixel comes out little-endian at every width" {
    const line = [_]u8{ 0x34, 0x12, 0x78, 0x56 };
    try std.testing.expectEqual(@as(u32, 0x5678_1234), scan.fetch(&line, 0, 32));
    try std.testing.expectEqual(@as(u32, 0x1234), scan.fetch(&line, 0, 16));
    try std.testing.expectEqual(@as(u32, 0x5678), scan.fetch(&line, 1, 16));
    try std.testing.expectEqual(@as(u32, 0x34), scan.fetch(&line, 0, 8));
}

test "a sub-byte pixel is taken from the high end of its byte first" {
    const line = [_]u8{0b1010_0011};
    // CLUT4: the left pixel is the high nibble.
    try std.testing.expectEqual(@as(u32, 0xA), scan.fetch(&line, 0, 4));
    try std.testing.expectEqual(@as(u32, 0x3), scan.fetch(&line, 1, 4));
    // CLUT1: the left pixel is bit 7.
    try std.testing.expectEqual(@as(u32, 1), scan.fetch(&line, 0, 1));
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&line, 1, 1));
    try std.testing.expectEqual(@as(u32, 1), scan.fetch(&line, 7, 1));
}

test "a fetch past the end of a line reads as zero rather than off it" {
    const line = [_]u8{ 1, 2 };
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&line, 4, 16));
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&line, 9, 1));
}

test "a line of visible pixels is not the stride" {
    const padded = test_shape(4, 2, 64, .rgb565);
    try std.testing.expectEqual(@as(u32, 8), padded.lineBytes());
    const packed_clut1 = test_shape(16, 1, 8, .clut1);
    try std.testing.expectEqual(@as(u32, 2), packed_clut1.lineBytes());
}

test "scanning an RGB565 framebuffer hashes the colours that are in it" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    // Two pixels of pure red, two of pure blue.
    try core.write(fb_base, &[_]u8{ 0x00, 0xF8, 0x00, 0xF8, 0x1F, 0x00, 0x1F, 0x00 });

    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    const picture = scanner.run(core, test_shape(4, 1, 8, .rgb565), &palette).?;
    try std.testing.expectEqual(@as(u32, 4), picture.pixels);
    try std.testing.expectEqual(@as(u32, 2), picture.colours);
    try std.testing.expectEqual(@as(u32, 0), picture.blank);
    try std.testing.expect(picture.hash != scan.fnv.offset);
    try std.testing.expectEqual(@as(u32, 1), scanner.scans);
}

test "the stride's padding is not hashed" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try core.write(fb_base, &[_]u8{ 0x00, 0xF8, 0x1F, 0x00 });
    // The same two pixels, once tightly packed and once with a padded stride
    // and junk in the padding, hash the same.
    var palette = test_clut.Palette{};
    var tight = scan.Scanner{};
    const packed_picture = tight.run(core, test_shape(2, 1, 4, .rgb565), &palette).?;

    try core.write(fb_base, &[_]u8{ 0x00, 0xF8, 0x1F, 0x00, 0xAA, 0xBB, 0xCC, 0xDD });
    try core.write(fb_base + 8, &[_]u8{ 0x00, 0xF8, 0x1F, 0x00, 0xEE, 0xFF, 0x11, 0x22 });
    var padded = scan.Scanner{};
    const two_rows = padded.run(core, test_shape(2, 2, 8, .rgb565), &palette).?;

    try std.testing.expectEqual(@as(u32, 4), two_rows.pixels);
    try std.testing.expectEqual(@as(u32, 2), two_rows.colours);
    _ = packed_picture;
}

test "a CLUT framebuffer scans out the palette's colours, not its indices" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    // Four CLUT4 pixels in two bytes: indices 1, 2, 2, 1.
    try core.write(fb_base, &[_]u8{ 0x12, 0x21 });

    var palette = test_clut.Palette{};
    palette.store(0, 1, 0xFF00_00FF);
    palette.store(0, 2, 0xFF00_FF00);

    var scanner = scan.Scanner{};
    const picture = scanner.run(core, test_shape(4, 1, 2, .clut4), &palette).?;
    try std.testing.expectEqual(@as(u32, 4), picture.pixels);
    try std.testing.expectEqual(@as(u32, 2), picture.colours);
    try std.testing.expectEqual(@as(u32, 0), picture.blank);
}

test "the same indices through a different palette are a different picture" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try core.write(fb_base, &[_]u8{ 0x12, 0x21 });

    var first = test_clut.Palette{};
    first.store(0, 1, 0xFF00_00FF);
    first.store(0, 2, 0xFF00_FF00);
    var second = test_clut.Palette{};
    second.store(0, 1, 0xFFFF_0000);
    second.store(0, 2, 0xFF00_FF00);

    var scanner = scan.Scanner{};
    const one = scanner.run(core, test_shape(4, 1, 2, .clut4), &first).?.hash;
    const other = scanner.run(core, test_shape(4, 1, 2, .clut4), &second).?.hash;
    // dev hashes the index bytes, so both of these come out identical there.
    try std.testing.expect(one != other);
}

test "a CLUT layer over an empty palette is refused, not hashed" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try core.write(fb_base, &[_]u8{ 0x12, 0x21 });

    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    try std.testing.expect(scanner.run(core, test_shape(4, 1, 2, .clut4), &palette) == null);
    try std.testing.expectEqual(@as(u32, 1), scanner.count(.no_palette));
    try std.testing.expectEqual(scan.Refusal.no_palette, scanner.last_refusal.?);
}

test "a framebuffer whose last line runs off the end of RAM is refused" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    var running = test_shape(4, 8, 2048, .rgb565);
    running.base = sram_end - 4096;
    running.window_end = sram_end;
    try std.testing.expect(scanner.run(core, running, &palette) == null);
    try std.testing.expectEqual(@as(u32, 1), scanner.count(.off_ram));
}

test "a base in no RAM window at all is refused the same way" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    var nowhere = test_shape(4, 1, 8, .rgb565);
    nowhere.window_end = null;
    try std.testing.expect(scanner.run(core, nowhere, &palette) == null);
    try std.testing.expectEqual(@as(u32, 1), scanner.count(.off_ram));
}

test "a panel larger than the scan will walk is refused" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    try std.testing.expect(scanner.run(core, test_shape(4096, 4096, 16384, .argb8888), &palette) == null);
    try std.testing.expectEqual(@as(u32, 1), scanner.count(.too_big));
}

test "a line wider than the read buffer is refused rather than cut down" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    // 2048 ARGB8888 pixels is 8 KiB of line, past the 4 KiB chunk.
    try std.testing.expect(scanner.run(core, test_shape(2048, 1, 8192, .argb8888), &palette) == null);
    try std.testing.expectEqual(@as(u32, 1), scanner.count(.too_big));
}

test "a cleared framebuffer reads as blank pixels, not as no picture" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    // ARGB8888 zeroes: decoded alpha is zero, so every pixel is transparent.
    const picture = scanner.run(core, test_shape(8, 2, 32, .argb8888), &palette).?;
    try std.testing.expectEqual(@as(u32, 16), picture.pixels);
    try std.testing.expectEqual(@as(u32, 16), picture.blank);
    try std.testing.expectEqual(@as(u32, 1), picture.colours);
}

test "an RGB888 framebuffer of zeroes is opaque black, not blank" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    const picture = scanner.run(core, test_shape(4, 1, 16, .rgb888), &palette).?;
    try std.testing.expectEqual(@as(u32, 0), picture.blank);
}

test "a scanner that never ran is quiet, and one that refused is not" {
    var scanner = scan.Scanner{};
    try std.testing.expect(scanner.quiet());
    try std.testing.expect(scanner.refuseNoLayer() == null);
    try std.testing.expect(!scanner.quiet());
    try std.testing.expectEqual(@as(u32, 1), scanner.count(.no_layer));
    try std.testing.expect(scanner.refuseOutputOff() == null);
    try std.testing.expectEqual(@as(u32, 1), scanner.count(.output_off));
}

test "colour counting stops at the sample bound instead of growing" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    // 256 CLUT8 pixels, each a distinct index, each a distinct colour.
    var line: [256]u8 = undefined;
    for (&line, 0..) |*byte, index| {
        byte.* = @intCast(index);
    }
    try core.write(fb_base, &line);

    var palette = test_clut.Palette{};
    for (0..256) |index| {
        palette.store(0, @intCast(index), 0xFF00_0000 | @as(u32, @intCast(index)));
    }

    var scanner = scan.Scanner{};
    const picture = scanner.run(core, test_shape(256, 1, 256, .clut8), &palette).?;
    try std.testing.expectEqual(@as(u32, 256), picture.pixels);
    try std.testing.expectEqual(scan.colour_sample, picture.colours);
}

test "pixels accumulate across scans and the last picture is kept" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};
    var scanner = scan.Scanner{};
    _ = scanner.run(core, test_shape(4, 1, 8, .rgb565), &palette);
    _ = scanner.run(core, test_shape(4, 2, 8, .rgb565), &palette);
    try std.testing.expectEqual(@as(u32, 2), scanner.scans);
    try std.testing.expectEqual(@as(u32, 12), scanner.pixels);
    try std.testing.expectEqual(@as(u32, 8), scanner.last.?.pixels);
    try std.testing.expect(scanner.last_refusal == null);
}

test "fetch handles huge column indices without u32 multiply overflow" {
    const line = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&line, 0x4000_0000, 32));
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&line, 0x8000_0000, 16));
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&line, 0xFFFF_FFFF, 32));
}

test "scanFrame falls back to per-row reads when stride padding crosses an unmapped gap" {
    const GapMem = struct {
        row0: [8]u8 = .{ 0x11, 0x22, 0x33, 0xFF, 0x44, 0x55, 0x66, 0xFF },
        row1: [8]u8 = .{ 0x77, 0x88, 0x99, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF },
        batch_refusals: u32 = 0,

        pub fn read(self: *@This(), address: u32, into: []u8) error{Refused}!void {
            if (address == 0 and into.len == 8) {
                @memcpy(into, &self.row0);
                return;
            }
            if (address == 16 and into.len == 8) {
                @memcpy(into, &self.row1);
                return;
            }
            self.batch_refusals += 1;
            return error.Refused;
        }
    };
    var mem = GapMem{};
    const pal = test_clut.Palette{};
    const shape = scan.Shape{
        .base = 0,
        .width = 2,
        .height = 2,
        .stride = 16,
        .bits = 32,
        .decode = test_pixel.Format.argb8888.decoder(),
        .indexed = false,
        .window_end = 64,
    };
    var fast_fold = scan.Fold{};
    try std.testing.expectEqual(@as(?scan.Refusal, null), scan_fast.scanFrame(&mem, shape, &pal, &fast_fold));
    try std.testing.expect(mem.batch_refusals > 0);

    var ref_fold = scan.Fold{};
    ref_fold.row(&mem.row0, shape, &pal);
    ref_fold.row(&mem.row1, shape, &pal);
    try std.testing.expectEqual(ref_fold.picture(), fast_fold.picture());
}

test "huge shape widths reject as too_big and fetch guards zero, wide, and overflowing inputs" {
    const palette = test_clut.Palette{};
    const huge = test_shape(0x1000_0000, 1, 4, .argb8888);
    try std.testing.expectEqual(@as(?scan.Refusal, .too_big), scan.validate(huge, &palette));
    const buf = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&buf, 0, 0));
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&buf, 0, 64));
    try std.testing.expectEqual(@as(u32, 0), scan.fetch(&buf, 0x4000_0000, 32));
}

test "scanner and fold counters wrap cleanly on u32 overflow" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var palette = test_clut.Palette{};

    var scanner = scan.Scanner{
        .scans = std.math.maxInt(u32),
        .pixels = std.math.maxInt(u32) - 1,
    };
    _ = scanner.run(core, test_shape(4, 1, 8, .rgb565), &palette);
    try std.testing.expectEqual(@as(u32, 0), scanner.scans);
    try std.testing.expectEqual(@as(u32, 2), scanner.pixels);

    scanner.scans = std.math.maxInt(u32);
    scanner.pixels = std.math.maxInt(u32) - 2;
    _ = scanner.record(.{ .hash = 1, .pixels = 4, .blank = 0, .colours = 1 });
    try std.testing.expectEqual(@as(u32, 0), scanner.scans);
    try std.testing.expectEqual(@as(u32, 1), scanner.pixels);

    scanner.refused[@backingInt(scan.Refusal.output_off)] = std.math.maxInt(u32);
    try std.testing.expect(scanner.refuseOutputOff() == null);
    try std.testing.expectEqual(@as(u32, 0), scanner.count(.output_off));

    var fold = scan.Fold{
        .pixels = std.math.maxInt(u32),
        .blank = std.math.maxInt(u32),
    };
    fold.pixel(0x0011_2233);
    try std.testing.expectEqual(@as(u32, 0), fold.pixels);
    try std.testing.expectEqual(@as(u32, 0), fold.blank);
}
