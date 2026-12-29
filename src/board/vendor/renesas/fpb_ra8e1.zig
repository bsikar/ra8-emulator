//! Peripheral wiring for the single-core RA8E1 / FPB-RA8E1 machine profile
//! (`R01UH1129EJ0110` Rev.1.10 & `R20UT5474EG0100` Rev.1.00).
const std = @import("std");

const Board = @import("../../board.zig").Board;
const catalog = @import("ra8_chip").core.machine.catalog;
const ChipEventTable = @import("ra8_chip").periph.elc.chip_events.ChipEventTable;
const fcache = @import("ra8_chip").vendor.renesas.ra8e1.fcache;
const gpio = @import("ra8_chip").periph.gpio;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const mstp = @import("ra8_chip").periph.mstp;
const ra8e1 = @import("ra8_chip").vendor.renesas.ra8e1;
const registry = @import("ra8_chip").periph.registry;
const sci = @import("ra8_chip").periph.sci;
const sci_event = @import("ra8_chip").periph.sci.event;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const wiring = @import("../../wiring.zig");

const icu_slots: u32 = 96;

/// Attach only the on-chip peripherals and board wiring present on FPB-RA8E1.
pub fn attach(self: *Board, memory: Guest) !void {
    try wiring.attachGate(self);
    self.modules.resetRa8e1();

    self.pins = gpio.Gpio.init();
    self.pins.pullUp(0, 9); // S1 = P009 active-low (R20UT5474EG0100 Table 2).
    try self.bus.add(self.pins.blockRa8e1());
    self.pinfunc.resetRa8e1();
    for (self.pinfunc.blocksRa8e1()) |block| {
        try self.bus.add(block);
    }

    try self.bus.add(self.protection.block());
    try self.bus.add(self.protection.nsBlock());
    self.fcache = fcache.Fcache.init(&self.protection);
    try self.bus.add(self.fcache.block());

    try wiring.attachSharedProtected(self, false);
    self.oscillators.resetRa8e1();
    self.tree.resetRa8e1();

    self.serial.configureRa8e1();
    for (self.serial.blocksRa8e1()) |block| {
        try self.bus.add(block);
    }
    self.pwm.attachPoeg(&self.shutoff);
    for (self.pwm.blocksRa8e1()) |block| {
        try self.bus.add(block);
    }
    try self.wire.attachRiicOnly(&self.bus);
    self.wire.clock(&self.time.base);
    try self.usb.attachFs(&self.bus);
    self.trace.memory = memory;

    try wiring.attachSharedPeripherals(self, memory);
    const chip_events = ChipEventTable.forPeripheralSet(.ra8e1);
    self.pwm.setEvents(chip_events);
    self.interval.setEvents(chip_events);
    self.lowpower.setEvents(chip_events);
    self.clock.setEvents(chip_events);
    self.dma.setEvents(chip_events);
    self.links.setEvents(chip_events);
    self.can.setEvents(chip_events);
    self.usb.setEvents(chip_events);
    self.serial.setEvents(chip_events);
    self.events.issuer = &self.bus.issuer;
    try self.bus.add(self.events.blockSlots(icu_slots));
    try self.bus.add(self.events.pinsBlockRa8e1());
    try self.bus.add(self.events.nmiBlock());

    try ra8e1.seedMemory(memory);
}

fn testAllocBoard() !*Board {
    const board = try std.testing.allocator.create(Board);
    board.* = Board.init(std.testing.allocator);
    board.machine = &catalog.ra8e1;
    return board;
}

fn testFreeBoard(board: *Board) void {
    board.deinit();
    std.testing.allocator.destroy(board);
}

test "RA8E1 board attaches cleanly under the registry block cap" {
    var store = try Store.initFor(null, catalog.ra8e1.memory);
    defer store.deinit();
    const board = try testAllocBoard();
    defer testFreeBoard(board);
    try wiring.attachBlocks(board, .{ .store = &store });

    try std.testing.expect(board.bus.count > 0);
    try std.testing.expect(board.bus.count < registry.max_blocks);
    try std.testing.expect(board.transfers.twin == null);
    try std.testing.expect(board.pins.pinLevel(0, 9));
    try std.testing.expect(!board.pins.pinLevel(0, 8));
}

test "RA8E1 routes line console and ELC events to SCI9 while leaving SCI5..8 absent" {
    var store = try Store.initFor(null, catalog.ra8e1.memory);
    defer store.deinit();
    const board = try testAllocBoard();
    defer testFreeBoard(board);
    try wiring.attachBlocks(board, .{ .store = &store });

    try std.testing.expectEqual(sci_event.ra8e1_console_channel, board.serial.console_index);
    const sci9_ccr0 = sci.regAddress(9, sci.off_ccr0);
    const sci9_tdr = sci.regAddress(9, sci.off_tdr);
    const sci8_ccr0 = sci.regAddress(8, sci.off_ccr0);

    const mstp_b: u32 = mstp.win_base + 4;
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(sci8_ccr0, 4));
    try std.testing.expect(board.bus.tryWrite(mstp_b, 4, ~(@as(u32, 1) << 22)));
    try std.testing.expect(
        board.bus.tryWrite(sci9_ccr0, 4, sci.ccr0.te | sci.ccr0.re | sci.ccr0.rie | sci.ccr0.tie | sci.ccr0.teie),
    );
    board.serial.feedConsole("Z");
    const due = board.serial.dueEvents();
    const want = [_]u16{ sci_event.ra8e1_console.txi, sci_event.ra8e1_console.tei, sci_event.ra8e1_console.rxi };
    try std.testing.expectEqualSlices(u16, &want, due.constSlice());

    for ("ok\n") |ch| {
        try std.testing.expect(board.bus.tryWrite(sci9_tdr, 4, ch));
    }
    try std.testing.expectEqualStrings("ok", board.serial.line.slice());
    try std.testing.expectEqual(@as(u32, 'Z'), board.bus.tryRead(sci.regAddress(9, sci.off_rdr), 4).?);
}

test "RA8E1 attaches USBFS and RIIC while omitting USBHS and I3C" {
    var store = try Store.initFor(null, catalog.ra8e1.memory);
    defer store.deinit();
    const board = try testAllocBoard();
    defer testFreeBoard(board);
    try wiring.attachBlocks(board, .{ .store = &store });

    try std.testing.expect(board.bus.tryRead(0x4025_0000, 2) != null);
    try std.testing.expect(board.bus.tryRead(0x4025_E000, 1) != null);
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x4035_1000, 4));
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x4035_F000, 4));
}
