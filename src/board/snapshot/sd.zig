//! The board's two SD cards in a snapshot (RA8EMU-664): the SPI-mode card
//! on SCI0 and the SD host controller with its card, as one `sd` section.
//!
//! This file only keeps the order, which is the format: the SPI-mode card,
//! the host controller, the SD-bus card. Each model saves its own half
//! (components/sd_card/snapshot.zig, chip/periph/sdhi/snapshot.zig,
//! RA8EMU-1104). Not saved: the card's line on SCI0 (a pointer to the card,
//! wiring) and the volume `--sd-new` formatted (run report only).
const builtin = @import("builtin");
const std = @import("std");

const heap = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

const blocks = @import("ra8_snapshot").blocks;
const Bus = @import("ra8_components").sd_card.bus_card.Card;
const cards = @import("ra8_components").sd_card.snapshot;
const Controller = @import("ra8_chip").periph.sdhi.Sdhi;
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const host = @import("ra8_chip").periph.sdhi.snapshot;
const Spi = @import("ra8_components").sd_card.Card;

const Prepared = struct {
    spi: cards.Staged(Spi),
    controller0: Controller,
    bus0: cards.Staged(Bus),
    controller1: Controller,
    bus1: cards.Staged(Bus),
};

pub const Error = file.Error || fields.Error || error{ Missing, OutOfMemory };

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, board);
    try file.writeSectionHeader(writer, .sd, counter.fullCount());
    try body(writer, board);
}

fn body(writer: anytype, board: anytype) !void {
    try cards.writeSpi(writer, &board.sd);
    try host.write(writer, &board.card[0]);
    try cards.writeBus(writer, &board.host_card);
    try host.write(writer, &board.card[1]);
    try cards.writeBus(writer, &board.host_card1);
}

/// All or nothing: both cards and the controller change only once the whole
/// section read cleanly, every index is inside its buffer and both block
/// maps are built.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    var staged = try prepare(board, bytes);
    var spi_map = try staged.spi.build();
    errdefer blocks.free(&spi_map);
    var bus0_map = try staged.bus0.build();
    errdefer blocks.free(&bus0_map);
    const bus1_map = try staged.bus1.build();
    staged.spi.install(&board.sd, spi_map);
    board.card[0] = staged.controller0;
    staged.bus0.install(&board.host_card, bus0_map);
    board.card[1] = staged.controller1;
    staged.bus1.install(&board.host_card1, bus1_map);
}

/// Parse every card, controller field and block index without changing state
/// or allocating block maps. Startup admission uses the same parser as load.
pub fn validate(bytes: []const u8) Error!void {
    const blank = .{
        .sd = Spi.init(heap),
        .card = .{ Controller.init(), Controller.init() },
        .host_card = Bus.init(heap),
        .host_card1 = Bus.init(heap),
    };
    _ = try prepare(&blank, bytes);
}

fn prepare(board: anytype, bytes: []const u8) Error!Prepared {
    const section = try file.Reader.find(bytes, .sd) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    const spi = try cards.readSpi(&cursor, &board.sd);
    const controller0 = try host.read(&cursor, &board.card[0]);
    const bus0 = try cards.readBus(&cursor, &board.host_card);
    const controller1 = try host.read(&cursor, &board.card[1]);
    const bus1 = try cards.readBus(&cursor, &board.host_card1);
    const ok = cursor.done() and cards.spiFits(&spi.card) and
        host.fits(&controller0) and host.fits(&controller1);
    if (!ok) return Error.BadValue;
    return .{
        .spi = spi,
        .controller0 = controller0,
        .bus0 = bus0,
        .controller1 = controller1,
        .bus1 = bus1,
    };
}

const TestStand = struct {
    sd: Spi,
    card: [2]Controller,
    host_card: Bus,
    host_card1: Bus,

    fn init() TestStand {
        const allocator = std.testing.allocator;
        return .{
            .sd = Spi.init(allocator),
            .card = .{ Controller.init(), Controller.init() },
            .host_card = Bus.init(allocator),
            .host_card1 = Bus.init(allocator),
        };
    }

    fn deinit(self: *TestStand) void {
        self.sd.deinit();
        self.host_card.deinit();
        self.host_card1.deinit();
    }
};

fn testFilled(byte: u8) [512]u8 {
    return @splat(byte);
}

fn testBusy() !TestStand {
    var board = TestStand.init();
    errdefer board.deinit();
    try std.testing.expect(board.sd.img.write(7, &testFilled(0xA5)));
    try std.testing.expect(board.sd.img.write(2, &testFilled(0x3C)));
    board.sd.ready = true;
    board.sd.commands = 12;
    board.sd.erase_lo = 4;
    try std.testing.expect(board.host_card.write(40, &testFilled(0x77)));
    board.host_card.state = .tran;
    board.card[0].reads = 3;
    board.card[0].regs[2] = 0xDEAD;
    try std.testing.expect(board.host_card1.write(12, &testFilled(0x55)));
    board.card[1].reads = 7;
    board.card[1].regs[2] = 0xBEEF;
    return board;
}

fn testSaved(board: *const TestStand, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(board, &list.writer);
}

test "both cards round-trip byte for byte and read back their blocks" {
    var board = try testBusy();
    defer board.deinit();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var fresh = TestStand.init();
    defer fresh.deinit();
    try std.testing.expect(fresh.sd.img.write(9, &testFilled(1)));
    try load(&fresh, list.written());
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try testSaved(&fresh, &again);
    try std.testing.expectEqualSlices(u8, list.written(), again.written());
    var out: [512]u8 = undefined;
    try std.testing.expect(fresh.sd.img.read(7, &out));
    try std.testing.expectEqual(@as(u8, 0xA5), out[511]);
    try std.testing.expect(fresh.sd.img.read(9, &out));
    try std.testing.expectEqual(@as(u8, 0), out[0]);
    try std.testing.expectEqual(@as(u32, 1), fresh.host_card.held());
    try std.testing.expect(fresh.host_card.read(40, &out));
    try std.testing.expectEqual(@as(u8, 0x77), out[100]);
    try std.testing.expectEqual(@as(u32, 7), fresh.card[1].reads);
    try std.testing.expectEqual(@as(u32, 0xBEEF), fresh.card[1].regs[2]);
    try std.testing.expect(fresh.host_card1.read(12, &out));
    try std.testing.expectEqual(@as(u8, 0x55), out[0]);
}

test "a block past capacity or out of order is BadValue and nothing changes" {
    var board = try testBusy();
    defer board.deinit();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSaved(&board, &list);
    var fresh = TestStand.init();
    defer fresh.deinit();
    fresh.sd.commands = 5;
    const bad = try std.testing.allocator.dupe(u8, list.written());
    defer std.testing.allocator.free(bad);
    // The SPI card's blocks are written 2 then 7; renumber the first to 9
    // (out of order), then past the card's end.
    const first = std.mem.indexOf(u8, bad, &[_]u8{ 2, 0, 0, 0 } ++ @as([4]u8, @splat(0x3C))).?;
    std.mem.writeInt(u32, bad[first..][0..4], 9, .little);
    try std.testing.expectError(error.BadValue, validate(bad));
    try std.testing.expectError(error.BadValue, load(&fresh, bad));
    std.mem.writeInt(u32, bad[first..][0..4], 0xFFFF_FFF0, .little);
    try std.testing.expectError(error.BadValue, load(&fresh, bad));
    try std.testing.expectEqual(@as(u32, 5), fresh.sd.commands);
    try std.testing.expectEqual(@as(usize, 0), fresh.sd.img.held());
}

test "a missing section or a cut payload leaves both cards untouched" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    try std.testing.expectError(error.Missing, validate(list.written()));
    var fresh = TestStand.init();
    defer fresh.deinit();
    fresh.card[0].reads = 9;
    try std.testing.expectError(error.Missing, load(&fresh, list.written()));
    var board = try testBusy();
    defer board.deinit();
    list.clearRetainingCapacity();
    try testSaved(&board, &list);
    try std.testing.expect(std.meta.isError(load(&fresh, list.written()[0 .. list.written().len - 1])));
    try std.testing.expectEqual(@as(u32, 9), fresh.card[0].reads);
    try std.testing.expectEqual(@as(u32, 0), fresh.host_card.held());
}
