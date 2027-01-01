//! The width and bit order of an SPI_B frame, read out of SPCMD0.
//!
//! SPDR carries a word; how much of that word leaves the channel is
//! SPCMD0's business. SPB[20:16] holds N-1 for an N-bit frame
//! (ra8_hal/regs/spi.zig, HUM Ch 43.2.7 p 2893) and the header names exactly
//! three encodings the driver programmes: 0x07 for 8 bits, 0x0F for 16 and
//! 0x1F for 32. LSBF (bit 12) decides which end of the frame goes out
//! first.
//!
//! The driver depends on both. `internal_apply_bit_width` in ra8_hal/spi_b.zig
//! rewrites SPB before a transfer and then pushes whole uint16_t or
//! uint32_t units into SPDR, and `internal_spcmd` sets LSBF from the
//! caller's config. A model that clocks eight bits whatever SPB says hands
//! a 16-bit transfer back its low byte and loses the other half, which is
//! what this file exists to stop.
//!
//! AN UNNAMED SPB ENCODING KEEPS THE EIGHT-BIT DEFAULT. HUM lists more of
//! the field than the header carries, and inventing widths for the values
//! the tree does not name would be making the numbers up. Anything outside
//! the three named encodings counts as unnamed, leaves the frame at eight
//! bits, and is reported, the way the AGT does with a count source it does
//! not recognise. A cleared field is the exception: SPCMD0 reads zero out
//! of reset, so an image that never programmes it has not selected a bad
//! width, it has selected nothing, and the default stands without a
//! complaint on the report.
//!
//! A FRAME MOVES WHOLE, SO THE ACCESS HAS TO CARRY IT. SPDR is a data
//! port, not a bag of independently addressable bits: one store clocks one
//! frame and one read takes one. An access that cannot carry the frame SPB
//! selects has no half-frame to move, so `carriedBy` decides, and spi.zig
//! refuses the access rather than clocking or eating a frame on its
//! account.
//!
//! LSB-FIRST IS ONLY VISIBLE ON THE WIRE. A loopback tie shifts out and
//! back in at the same end, so the word returns unchanged whichever way it
//! went. A device on the line clocks MSB-first, so a frame sent LSB-first
//! reaches it reversed and what it drives comes back reversed again. That
//! is the model's own reading of a headless wire, stated rather than
//! implied.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Where the command registers sit in a channel's window
/// (ra8_hal/regs/spi.zig: SPCMD0 at +0x14, eight slots of four bytes).
pub const off = struct {
    pub const spcmd0: u32 = 0x14;
    pub const registers: usize = 8;
};

/// The SPCMD0 fields this file reads.
pub const field = struct {
    /// SPB[20:16], the data length, holding N-1 for an N-bit frame.
    pub const spb: u32 = 0x001F_0000;
    pub const spb_shift: u5 = 16;
    /// LSBF, bit 12.
    const lsbf: u32 = 0x0000_1000;
    /// SSLA[6:4], chip-select line index (`000=SSL0 .. 011=SSL3`, HUM Ch 43.2.7).
    pub const ssla: u32 = 0x0000_0070;
    pub const ssla_shift: u5 = 4;
};

/// Decode the active chip-select line (`SSL0..SSL3`) from `SPCMD0.SSLA`.
pub fn selectOf(spcmd0: u32) u2 {
    const raw = (spcmd0 & field.ssla) >> field.ssla_shift;
    return if (raw < 4) @intCast(raw) else 0;
}

/// The SPB encodings ra8_hal/regs/spi.zig names.
pub const spb = struct {
    const eight: u32 = 0x07;
    pub const sixteen: u32 = 0x0F;
    pub const thirty_two: u32 = 0x1F;
};

/// The frame widths those encodings select.
pub const Width = enum(u6) {
    eight = 8,
    sixteen = 16,
    thirty_two = 32,

    pub fn bits(self: Width) u6 {
        return @backingInt(self);
    }

    /// The part of a word a frame this wide carries.
    pub fn mask(self: Width) u32 {
        if (self == .thirty_two) return 0xFFFF_FFFF;
        return (@as(u32, 1) << @intCast(self.bits())) - 1;
    }

    /// Whole bytes in the frame. Every named width is a byte multiple, and
    /// a byte is the unit a device on the line takes.
    pub fn bytes(self: Width) u6 {
        return self.bits() / 8;
    }
};

/// The width SPCMD0 selects, or null when the field holds an encoding the
/// tree does not name. A cleared field selects nothing, which is not the
/// same as naming a width, so it answers null too; `of` tells the two
/// apart.
pub fn widthOf(spcmd: u32) ?Width {
    return switch ((spcmd & field.spb) >> field.spb_shift) {
        spb.eight => .eight,
        spb.sixteen => .sixteen,
        spb.thirty_two => .thirty_two,
        else => null,
    };
}

/// Whether SPCMD0's data length is still at its reset value.
pub fn cleared(spcmd: u32) bool {
    return spcmd & field.spb == 0;
}

/// What SPCMD0 says a frame looks like.
pub const Frame = struct {
    width: Width = .eight,
    lsb_first: bool = false,
    /// False when SPB held a value the tree does not name and did not
    /// leave cleared, so the width above is the default standing in for a
    /// field the model could not read.
    named: bool = true,

    pub fn bits(self: Frame) u6 {
        return self.width.bits();
    }

    pub fn mask(self: Frame) u32 {
        return self.width.mask();
    }

    /// The frame as it leaves the channel: trimmed to the width, and
    /// reversed when the low bit goes out first.
    pub fn onWire(self: Frame, word: u32) u32 {
        const trimmed = word & self.mask();
        return if (self.lsb_first) reverse(trimmed, self.bits()) else trimmed;
    }

    /// The other direction, for what the line drives back.
    pub fn fromWire(self: Frame, word: u32) u32 {
        return self.onWire(word);
    }

    /// Whether an access of this width, starting at this lane of SPDR,
    /// names the whole frame. SPDR carries one frame sitting at the bottom
    /// of the register, so an access narrower than the frame cannot carry
    /// it and an access starting above lane zero does not name it. A wider
    /// access is fine: the driver reads the register and the frame is in
    /// the low bits of what it gets.
    pub fn carriedBy(self: Frame, lane: u32, width: u3) bool {
        if (lane != 0) return false;
        return @as(u16, width) * 8 >= @as(u16, self.bits());
    }
};

/// Read a channel's frame out of its SPCMD0 word.
pub fn of(spcmd: u32) Frame {
    const selected = widthOf(spcmd);
    return .{
        .width = selected orelse .eight,
        .lsb_first = spcmd & field.lsbf != 0,
        .named = selected != null or cleared(spcmd),
    };
}

/// Turn a frame end for end, so the bit that was shifted out first arrives
/// where a MSB-first receiver expects it.
pub fn reverse(word: u32, bits: u6) u32 {
    if (bits == 0 or bits > 32) return 0;
    var out: u32 = 0;
    var taken: u6 = 0;
    while (taken < bits) : (taken += 1) {
        const bit = (word >> @intCast(taken)) & 1;
        out |= bit << @intCast(bits - 1 - taken);
    }
    return out;
}

const frame = chip_root.periph.spi.frame;

test "a cleared SPCMD0 is an eight-bit MSB-first frame" {
    const f = frame.of(0);
    try std.testing.expectEqual(@as(u6, 8), f.bits());
    try std.testing.expect(!f.lsb_first);
    try std.testing.expect(f.named);
}

test "the three named SPB encodings select their widths" {
    try std.testing.expectEqual(frame.Width.eight, frame.widthOf(frame.spb.eight << frame.field.spb_shift).?);
    try std.testing.expectEqual(frame.Width.sixteen, frame.widthOf(frame.spb.sixteen << frame.field.spb_shift).?);
    try std.testing.expectEqual(frame.Width.thirty_two, frame.widthOf(frame.spb.thirty_two << frame.field.spb_shift).?);
}

test "an encoding the tree does not name is unnamed, not invented" {
    const f = frame.of(0x0A << frame.field.spb_shift);
    try std.testing.expect(!f.named);
    try std.testing.expectEqual(@as(u6, 8), f.bits());
}

test "a cleared data length selected nothing, so nothing is complained about" {
    try std.testing.expect(frame.cleared(0));
    try std.testing.expect(frame.cleared(frame.field.lsbf));
    try std.testing.expect(!frame.cleared(frame.spb.eight << frame.field.spb_shift));
    try std.testing.expect(frame.of(frame.field.lsbf).named);
}

test "the width masks the part of the word the frame carries" {
    try std.testing.expectEqual(@as(u32, 0xFF), frame.Width.eight.mask());
    try std.testing.expectEqual(@as(u32, 0xFFFF), frame.Width.sixteen.mask());
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), frame.Width.thirty_two.mask());
}

test "a width is a whole number of bytes" {
    try std.testing.expectEqual(@as(u6, 1), frame.Width.eight.bytes());
    try std.testing.expectEqual(@as(u6, 2), frame.Width.sixteen.bytes());
    try std.testing.expectEqual(@as(u6, 4), frame.Width.thirty_two.bytes());
}

test "LSBF is read out of bit 12" {
    try std.testing.expect(frame.of(frame.field.lsbf).lsb_first);
    try std.testing.expect(!frame.of(0).lsb_first);
}

test "a sixteen-bit frame keeps both halves" {
    const f = frame.of(frame.spb.sixteen << frame.field.spb_shift);
    try std.testing.expectEqual(@as(u32, 0xABCD), f.onWire(0xABCD));
}

test "an eight-bit frame drops what sits above it" {
    const f = frame.of(0);
    try std.testing.expectEqual(@as(u32, 0xCD), f.onWire(0xABCD));
}

test "a thirty-two-bit frame carries the whole word" {
    const f = frame.of(frame.spb.thirty_two << frame.field.spb_shift);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), f.onWire(0xDEAD_BEEF));
}

test "LSB-first turns the frame end for end" {
    const f = frame.of(frame.field.lsbf);
    try std.testing.expectEqual(@as(u32, 0x80), f.onWire(0x01));
    try std.testing.expectEqual(@as(u32, 0x01), f.onWire(0x80));
}

test "a reversed frame reversed again is the frame" {
    const f = frame.of(frame.field.lsbf | (frame.spb.sixteen << frame.field.spb_shift));
    try std.testing.expectEqual(@as(u32, 0x1234), f.fromWire(f.onWire(0x1234)));
}

test "reversal stays inside the named width" {
    try std.testing.expectEqual(@as(u32, 0x8000), frame.reverse(0x0001, 16));
    try std.testing.expectEqual(@as(u32, 0x0001), frame.reverse(0x8000, 16));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), frame.reverse(0x0000_0001, 32));
}

test "a palindrome survives reversal" {
    try std.testing.expectEqual(@as(u32, 0x81), frame.reverse(0x81, 8));
}

test "LSB-first on a sixteen-bit frame reverses all sixteen bits" {
    const f = frame.of(frame.field.lsbf | (frame.spb.sixteen << frame.field.spb_shift));
    try std.testing.expectEqual(@as(u32, 0x0080), f.onWire(0x0100));
}

test "the command registers sit where the header puts them" {
    try std.testing.expectEqual(@as(u32, 0x14), frame.off.spcmd0);
    try std.testing.expectEqual(@as(usize, 8), frame.off.registers);
}

test "SPB is read out of bits 20 down to 16 and nothing else" {
    const noise: u32 = 0xFFE0_FFFF;
    try std.testing.expect(frame.cleared(noise));
    try std.testing.expect(frame.widthOf(noise) == null);
    try std.testing.expectEqual(
        frame.Width.sixteen,
        frame.widthOf(noise | (frame.spb.sixteen << frame.field.spb_shift)).?,
    );
}

test "carriedBy wants an access at least as wide as the frame" {
    const eight = frame.of(frame.spb.eight << frame.field.spb_shift);
    try std.testing.expect(eight.carriedBy(0, 1));
    try std.testing.expect(eight.carriedBy(0, 4));
    const sixteen = frame.of(frame.spb.sixteen << frame.field.spb_shift);
    try std.testing.expect(!sixteen.carriedBy(0, 1));
    try std.testing.expect(sixteen.carriedBy(0, 2));
    const wide = frame.of(frame.spb.thirty_two << frame.field.spb_shift);
    try std.testing.expect(!wide.carriedBy(0, 2));
    try std.testing.expect(wide.carriedBy(0, 4));
}

test "carriedBy wants the bottom lane of the register" {
    const eight = frame.of(frame.spb.eight << frame.field.spb_shift);
    try std.testing.expect(!eight.carriedBy(1, 1));
    try std.testing.expect(!eight.carriedBy(2, 2));
    try std.testing.expect(eight.carriedBy(0, 1));
}

test "an unprogrammed SPCMD0 is carried by any width at the bottom lane" {
    const reset = frame.of(0);
    try std.testing.expect(reset.carriedBy(0, 1));
    try std.testing.expect(reset.carriedBy(0, 4));
}

test "reverse returns zero on out-of-range widths instead of panicking" {
    try std.testing.expectEqual(@as(u32, 0), frame.reverse(0xDEAD_BEEF, 0));
    try std.testing.expectEqual(@as(u32, 0), frame.reverse(0xDEAD_BEEF, 33));
}
