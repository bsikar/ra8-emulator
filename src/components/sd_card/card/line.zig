//! The Pmod2 microSD card as something on an SCI channel's line.
//!
//! The card model itself (src/components/sd_card/card/card.zig) speaks one byte out, one
//! byte back, which is what an SPI_B channel drives it through. An SCI
//! channel in Simple-SPI mode drives the same wire and wants the same
//! exchange, but its device seam answers with a slice rather than a byte,
//! because a UART device (the AT modem) can answer a command with a whole
//! line. This file is that adapter and nothing else: one byte in, the card's
//! one byte out, held in a buffer the channel can borrow.
//!
//! WHY THE CARD MOVED OFF SPI_B. Where the card sits was the model's own
//! rule rather than a register, and sd_card.zig said so. The board says
//! otherwise: k_ra8_board_pmod2_sci_channel = 0, "Pmod2 (J25) Simple-SPI is
//! SCI0", and ra8_sdmmc_spi's transport helper takes an SCI channel and
//! brings it up in Simple-SPI controller mode. Every image in this tree that
//! reaches a card reaches it that way, so the card is on SCI0 and no longer
//! on SPI_B channel 0, where nothing was clocking it.
//!
//! ONE CARD, ONE LINE, still. The card is attached to this channel alone: a
//! single framer fed by two lines is what dev does, and two channels talking
//! at once would interleave into one command and neither would notice.
//!
//! NOT MODELLED, AND NOT GUESSED: the chip select. The driver drives CS
//! through a GPIO pin and the card self-frames off a command's `01xxxxxx`
//! lead bits instead, which is what sd_card.zig already documents. A card
//! deselected mid-command is therefore not a state this model has.
const std = @import("std");

const sci = @import("ra8_chip").periph.sci;
const sd_card = @import("card.zig");

/// Which SCI channel the card is wired to: Pmod2 (J25), which is SCI0
/// (k_ra8_board_pmod2_sci_channel in ra8_board_ek_ra8d2_connectors.h).
pub const line_channel: usize = 0;

/// The card, as an SCI device.
pub const Line = struct {
    card: *sd_card.Card,
    /// What the card drove back for the byte just clocked at it. The channel
    /// borrows this between calls, so it is a field rather than a local.
    answer: [1]u8 = .{0},

    pub fn init(card: *sd_card.Card) Line {
        return .{ .card = card };
    }

    pub fn feed(self: *Line, tx: u8) []const u8 {
        self.answer[0] = self.card.exchange(tx);
        return self.answer[0..1];
    }

    /// The seam the SCI channel drives the card through. `spi_only`: the
    /// card is on the channel's SPI pins, so it hears nothing while the
    /// channel is running as a UART.
    pub fn device(self: *Line) sci.Device {
        return .{ .context = self, .feedFn = feedThunk, .spi_only = true };
    }
};

fn feedThunk(context: *anyopaque, byte: u8) []const u8 {
    const self: *Line = @ptrCast(@alignCast(context));
    return self.feed(byte);
}

/// CCR3 with MOD set to Simple-SPI, the way ra8_sci_spi_init writes it.
const simple_spi_ccr3: u32 = sci.spi.mod.simple_spi << sci.spi.mod.shift;

test "the card is on Pmod2, which is SCI0" {
    try std.testing.expectEqual(@as(usize, 0), line_channel);
}

test "one byte in, the card's one byte back" {
    var card = sd_card.Card.init(std.testing.allocator);
    defer card.deinit();
    var line = Line.init(&card);

    const reply = line.feed(0xFF);
    try std.testing.expectEqual(@as(usize, 1), reply.len);
    try std.testing.expectEqual(@as(u8, 0xFF), reply[0]);
}

test "the answer survives until the next byte is clocked" {
    var card = sd_card.Card.init(std.testing.allocator);
    defer card.deinit();
    var line = Line.init(&card);

    const first = line.feed(0xFF);
    try std.testing.expectEqual(@as(u8, 0xFF), first[0]);
    _ = line.feed(0xFF);
    try std.testing.expectEqual(@as(usize, 1), first.len);
}

test "the card is on the channel's SPI pins, so it is spi_only" {
    var card = sd_card.Card.init(std.testing.allocator);
    defer card.deinit();
    var line = Line.init(&card);
    try std.testing.expect(line.device().spi_only);
}

test "a CMD0 frame clocked through the line is answered as a command" {
    var card = sd_card.Card.init(std.testing.allocator);
    defer card.deinit();
    var line = Line.init(&card);

    for (cmd0) |byte| {
        _ = line.feed(byte);
    }
    try std.testing.expect(!card.quiet());
}

/// CMD0, as ra8_sdmmc_spi clocks it: the command byte, four argument bytes
/// and the CRC7 with its stop bit.
const cmd0 = [_]u8{ 0x40, 0x00, 0x00, 0x00, 0x00, 0x95 };

fn clockFrame(block: *sci.Sci) void {
    const window = sci.win_base + sci.stride * line_channel;
    for (cmd0) |byte| {
        block.write(window + sci.off_tdr, 4, byte);
    }
}

test "a channel running as a UART does not reach the card" {
    var block = sci.Sci{};
    var card = sd_card.Card.init(std.testing.allocator);
    defer card.deinit();
    var line = Line.init(&card);
    block.attachDevice(line_channel, line.device());

    const window = sci.win_base + sci.stride * line_channel;
    block.write(window + sci.off_ccr0, 4, sci.ccr0.te | sci.ccr0.re);
    clockFrame(&block);
    try std.testing.expect(card.quiet());
}

test "the same frame in Simple-SPI mode does reach the card" {
    var block = sci.Sci{};
    var card = sd_card.Card.init(std.testing.allocator);
    defer card.deinit();
    var line = Line.init(&card);
    block.attachDevice(line_channel, line.device());

    const window = sci.win_base + sci.stride * line_channel;
    block.write(window + sci.off_ccr3, 4, simple_spi_ccr3);
    block.write(window + sci.off_ccr0, 4, sci.ccr0.te | sci.ccr0.re);
    clockFrame(&block);
    try std.testing.expect(!card.quiet());
}
