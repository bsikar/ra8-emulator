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
const octaclk = @import("ra8_chip").periph.octaclk;
const plug = @import("../../plug.zig");
const profile = @import("../../profile.zig");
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
    (profile.parse(profile.fpb_ra8e1) catch unreachable).applyFrontPanel(&self.pins, &self.touch_input);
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
    try self.rsip.attach(&self.bus);
    try self.bus.add(self.comparators.blockRa8e1());
    try self.bus.add(self.audio.blockRa8e1());
    try self.bus.add(self.adc.tsnBlock());
    try self.ra8e1.attach(&self.bus, memory);
    self.octa = octaclk.Octa.init(&self.branches);
    self.modules.octa = &self.octa;
    self.flash.octa = &self.octa;
    self.flash.part = self.nor.nor();
    try self.bus.add(self.flash.block());
    try plug.all(self);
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

const test_dtc = @import("ra8_chip").periph.dtc;
const test_elc = @import("ra8_chip").periph.elc;
const test_icu = @import("ra8_chip").periph.icu;
const test_request = @import("ra8_components").request;

test "RA8E1 ELSEGR0 conducts ELC links and activates DTC transfers on fpb_ra8e1" {
    const dtc = test_dtc;
    const elc = test_elc;
    const icu = test_icu;

    var store = try Store.initFor(null, catalog.ra8e1.memory);
    defer store.deinit();
    const guest: Guest = .{ .store = &store };
    const board = try testAllocBoard();
    defer testFreeBoard(board);
    try wiring.attachBlocks(board, guest);

    const sram = ra8e1.layout.sram_base;
    const vbase = sram + 0x1000;
    const desc_addr = sram + 0x1400;
    const src_addr = sram + 0x1800;
    const dst_addr = sram + 0x1900;
    try guest.writeWord(src_addr, 0xCAFE_BABE);
    try guest.writeWord(dst_addr, 0);
    // DTC normal-mode 32-bit transfer (SZ=10b -> bits 29:28, CRA=1)
    try guest.writeWord(desc_addr + 0x00, 0x2000_0000);
    try guest.writeWord(desc_addr + 0x04, src_addr);
    try guest.writeWord(desc_addr + 0x08, dst_addr);
    try guest.writeWord(desc_addr + 0x0C, 0x0001_0000);
    // Slot 0 vector points to descriptor
    try guest.writeWord(vbase, desc_addr);

    // Program DTC vector base + start, ICU slot 0 for RA8E1 SWEVT0 (0x083) + DTCE, and ELC link 0 -> 0x083
    try std.testing.expect(board.bus.tryWrite(dtc.win_base + dtc.off.dtcvbr, 4, vbase));
    try std.testing.expect(board.bus.tryWrite(dtc.win_base + dtc.off.dtcst, 1, dtc.field.start));
    try std.testing.expect(board.bus.tryWrite(icu.win_base, 4, icu.field.dtce | ChipEventTable.ra8e1.elc_swevt0));
    try std.testing.expect(board.bus.tryWrite(elc.win_base + elc.off.elcr, 1, elc.field.elcon));
    try std.testing.expect(board.bus.tryWrite(elc.win_base + elc.off.elsr, 2, ChipEventTable.ra8e1.elc_swevt0));

    // Three-step ELSEGR0 sequence: unlock -> arm -> trigger
    const elsegr0 = elc.win_base + elc.off.elsegr;
    try std.testing.expect(board.bus.tryWrite(elsegr0, 1, 0x00));
    try std.testing.expect(board.bus.tryWrite(elsegr0, 1, 0x40));
    try std.testing.expect(board.bus.tryWrite(elsegr0, 1, 0x41));

    try std.testing.expectEqual(@as(u32, 1), board.links.generated);
    try std.testing.expectEqual(@as(u32, 1), board.links.table.arrivals[0]);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try guest.readWord(dst_addr));
}

test "RA8E1 omits phantom dual-core blocks and attaches ADC12, DAC12, XSPI0, ETHERC0, FACI, RSIP, and plug.all" {
    const request = test_request;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store = try Store.initFor(null, catalog.ra8e1.memory);
    defer store.deinit();
    const board = try testAllocBoard();
    defer testFreeBoard(board);
    board.asks.keep(arena.allocator(), &.{try request.parse("max17048@i2c:riic@0x36")});
    try wiring.attachBlocks(board, .{ .store = &store });

    // Phantom dual-core blocks must be absent: CANFD1, SSIE1, ACMPHS4..5, DAC_B (0x4023_3000)
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x4038_2000, 4));
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x4025_D100, 4));
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x4023_6400, 1));
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x4023_3000, 4));

    // Present RA8E1 blocks: ADC120/121, TSN, TSN_CAL, DAC12, XSPI0, EDMAC0, ETHERC0, FACI, RSIP, SSIE0, ACMPHS0..3
    try std.testing.expect(board.bus.tryRead(ra8e1.adc12.adc0_base, 2) != null);
    try std.testing.expect(board.bus.tryRead(ra8e1.adc12.adc1_base, 2) != null);
    try std.testing.expect(board.bus.tryRead(ra8e1.adc12.tsn_cal_base, 4) != null);
    try std.testing.expect(board.bus.tryRead(0x4023_5000, 1) != null);
    try std.testing.expect(board.bus.tryRead(ra8e1.dac12.win_base, 2) != null);
    try std.testing.expect(board.bus.tryRead(0x4026_8000, 4) != null);
    try std.testing.expect(board.bus.tryRead(ra8e1.etherc.edmac_base, 4) != null);
    try std.testing.expect(board.bus.tryRead(ra8e1.etherc.etherc_base, 4) != null);
    try std.testing.expect(board.bus.tryRead(ra8e1.faci.reg_base + ra8e1.faci.off.fstatr, 4) != null);
    try std.testing.expect(board.bus.tryRead(0x403B_0000, 4) != null);
    try std.testing.expect(board.bus.tryRead(0x4025_D000, 4) != null);
    try std.testing.expect(board.bus.tryRead(0x4023_6300, 1) != null);
    try std.testing.expect(board.wire.controller.devices.find(0x36) != null);
}
