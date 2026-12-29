//! The two SD cards' halves of the `sd` snapshot section (RA8EMU-664,
//! RA8EMU-1104): the SPI-mode card (card.zig) and the SD-bus card
//! (bus_card.zig). Each goes as its plain state, its image's size, and the
//! blocks something wrote (snapshot/blocks.zig).
//!
//! Not saved, because a load rebuilds them: an image's allocator and its
//! block map. A load is two steps, so the board's section can read every
//! half before it changes anything: `read` gives a `Staged` card, and
//! `install` puts it in place once its block map is built.
const std = @import("std");

const blocks = @import("ra8_snapshot").blocks;
const bus_card = @import("bus/card.zig");
const BusCard = @import("bus/card.zig").Card;
const fields = @import("ra8_snapshot").fields;
const SpiCard = @import("card/card.zig").Card;

const image_wiring = .{ "allocator", "blocks", "obs" };

/// A card read from a payload and not yet in place: the live card with the
/// saved fields read over it, and the blocks its image is to hold.
pub fn Staged(comptime Card: type) type {
    return struct {
        const Self = @This();

        card: Card,
        list: blocks.List,

        /// The block map this card will hold. On failure nothing is left
        /// allocated.
        pub fn build(self: *const Self) error{OutOfMemory}!blocks.Map {
            return self.list.build(self.card.img.allocator);
        }

        /// Put this card in `live`'s place holding `map`, and free the
        /// blocks `live` held.
        pub fn install(self: *Self, live: *Card, map: blocks.Map) void {
            blocks.free(&live.img.blocks);
            self.card.img.blocks = map;
            live.* = self.card;
        }
    };
}

pub fn writeSpi(writer: anytype, card: *const SpiCard) !void {
    try fields.writeExcept(writer, card.*, .{"img"});
    try fields.writeExcept(writer, card.img, image_wiring);
    try blocks.write(writer, &card.img.blocks);
}

pub fn readSpi(cursor: *fields.Cursor, live: *const SpiCard) fields.Error!Staged(SpiCard) {
    var card = live.*;
    try fields.readOver(cursor, &card, .{"img"});
    try fields.readOver(cursor, &card.img, image_wiring);
    return .{ .card = card, .list = try blocks.List.read(cursor, card.img.capacity_blocks) };
}

/// Whether the SPI card's command and reply indexes land inside their
/// buffers.
pub fn spiFits(card: *const SpiCard) bool {
    const reply = card.reply;
    if (card.collecting and card.cmd_len >= card.cmd.len) return false;
    if (card.cmd_len > card.cmd.len or reply.len > reply.buf.len or reply.pos > reply.len) {
        return false;
    }
    return switch (card.write.phase) {
        .idle, .token => card.write.count == 0,
        .data => card.write.count < card.write.buf.len,
        .crc => card.write.count < 2,
    };
}

/// The SD-bus card in its pre-RA8EMU-1053 field order (state, capacity,
/// past_end), so the bytes did not move when its store became an Image.
const bus_extra_skip = .{ "img", "state", "past_end" };

pub fn writeBus(writer: anytype, card: *const BusCard) !void {
    try fields.write(writer, card.state);
    try fields.writeExcept(writer, card.img, image_wiring);
    try fields.write(writer, card.past_end);
    try fields.writeExcept(writer, card.*, bus_extra_skip);
    try blocks.write(writer, &card.img.blocks);
}

pub fn readBus(cursor: *fields.Cursor, live: *const BusCard) fields.Error!Staged(BusCard) {
    var card = live.*;
    card.state = try fields.read(bus_card.State, cursor);
    try fields.readOver(cursor, &card.img, image_wiring);
    card.past_end = try fields.read(u32, cursor);
    try fields.readOver(cursor, &card, bus_extra_skip);
    return .{ .card = card, .list = try blocks.List.read(cursor, card.img.capacity_blocks) };
}

fn filled(byte: u8) [512]u8 {
    return @splat(byte);
}

fn busySpi() !SpiCard {
    var card = SpiCard.init(std.testing.allocator);
    errdefer card.deinit();
    try std.testing.expect(card.img.write(7, &filled(0xA5)));
    try std.testing.expect(card.img.write(2, &filled(0x3C)));
    card.ready = true;
    card.commands = 12;
    return card;
}

test "the SPI card's half reads back into a fresh card with its blocks" {
    var card = try busySpi();
    defer card.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeSpi(&out.writer, &card);

    var fresh = SpiCard.init(std.testing.allocator);
    defer fresh.deinit();
    try std.testing.expect(fresh.img.write(9, &filled(1)));
    var cursor: fields.Cursor = .{ .bytes = out.written() };
    var staged = try readSpi(&cursor, &fresh);
    try std.testing.expect(cursor.done());
    try std.testing.expect(spiFits(&staged.card));
    try std.testing.expectEqual(@as(u32, 0), fresh.commands);
    try std.testing.expectEqual(@as(usize, 1), fresh.img.held());

    staged.install(&fresh, try staged.build());
    try std.testing.expectEqual(@as(u32, 12), fresh.commands);
    try std.testing.expect(fresh.ready);
    try std.testing.expectEqual(@as(usize, 2), fresh.img.held());
    var block: [512]u8 = undefined;
    try std.testing.expect(fresh.img.read(7, &block));
    try std.testing.expectEqual(@as(u8, 0xA5), block[511]);
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try writeSpi(&again.writer, &fresh);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}

test "the SD-bus card goes as state, capacity, past_end, extra state, then its blocks" {
    var card = BusCard.init(std.testing.allocator);
    defer card.deinit();
    card.state = .tran;
    card.past_end = 0x0102_0304;
    card.bus_width_4 = true;
    card.high_speed = true;
    card.erase_start = 10;
    try std.testing.expect(card.write(40, &filled(0x77)));
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeBus(&out.writer, &card);
    const bytes = out.written();
    try std.testing.expectEqual(@as(u8, @backingInt(bus_card.State.tran)), bytes[0]);
    try std.testing.expectEqual(card.img.capacity_blocks, std.mem.readInt(u32, bytes[1..5], .little));
    try std.testing.expectEqual(@as(u32, 0x0102_0304), std.mem.readInt(u32, bytes[5..9], .little));

    var fresh = BusCard.init(std.testing.allocator);
    defer fresh.deinit();
    var cursor: fields.Cursor = .{ .bytes = bytes };
    var staged = try readBus(&cursor, &fresh);
    try std.testing.expect(cursor.done());
    try std.testing.expectEqual(bus_card.State.idle, fresh.state);
    staged.install(&fresh, try staged.build());
    try std.testing.expectEqual(bus_card.State.tran, fresh.state);
    try std.testing.expectEqual(@as(u32, 0x0102_0304), fresh.past_end);
    try std.testing.expect(fresh.bus_width_4);
    try std.testing.expect(fresh.high_speed);
    try std.testing.expectEqual(@as(?u32, 10), fresh.erase_start);
    try std.testing.expectEqual(@as(u32, 1), fresh.held());
}

test "a block past the card's end or out of order is refused before anything is built" {
    var card = try busySpi();
    defer card.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try writeSpi(&out.writer, &card);
    const bytes = out.written();
    // Blocks are written 2 then 7. Renumber the first past the second, then
    // past the card's end.
    const first = std.mem.indexOf(u8, bytes, &[_]u8{ 2, 0, 0, 0 } ++ @as([4]u8, @splat(0x3C))).?;
    var fresh = SpiCard.init(std.testing.allocator);
    defer fresh.deinit();
    for ([_]u32{ 9, 0xFFFF_FFF0 }) |number| {
        std.mem.writeInt(u32, bytes[first..][0..4], number, .little);
        var cursor: fields.Cursor = .{ .bytes = bytes };
        try std.testing.expectError(error.BadValue, readSpi(&cursor, &fresh));
    }
    try std.testing.expectEqual(@as(usize, 0), fresh.img.held());
}

test "a command or reply index outside its buffer does not fit" {
    var card = SpiCard.init(std.testing.allocator);
    defer card.deinit();
    try std.testing.expect(spiFits(&card));
    card.cmd_len = card.cmd.len + 1;
    try std.testing.expect(!spiFits(&card));
    card.cmd_len = 0;
    card.reply.len = 2;
    card.reply.pos = 3;
    try std.testing.expect(!spiFits(&card));
}

test "spiFits rejects out-of-range write counts and full collecting command buffers" {
    var card = SpiCard.init(std.testing.allocator);
    defer card.deinit();
    try std.testing.expect(spiFits(&card));

    card.collecting = true;
    card.cmd_len = card.cmd.len;
    try std.testing.expect(!spiFits(&card));
    card.collecting = false;
    try std.testing.expect(spiFits(&card));

    card.write.phase = .data;
    card.write.count = card.write.buf.len;
    try std.testing.expect(!spiFits(&card));

    card.write.phase = .crc;
    card.write.count = 2;
    try std.testing.expect(!spiFits(&card));

    card.write.phase = .idle;
    card.write.count = 1;
    try std.testing.expect(!spiFits(&card));
}
