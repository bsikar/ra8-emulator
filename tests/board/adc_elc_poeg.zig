//! Cross-module end-to-end regression tests for RA8EMU-1586, RA8EMU-1588, and RA8EMU-1590:
//! - CustomPart persistent ADC injection & dynamic sampler surviving live ADSTRn scans
//! - Per-group ADINTCR -> ADC_ADI0..8 delivery and ELC hardware scan triggers
//! - ELC ELSR[n] conduction from GPT overflow to GPT, ADC, DAC, IOPORT, and POEG
//! - POEG SSF and GTETRGn pin fault disabling GPT outputs, surfacing in readPwm(), and firing POEG IRQs
//! - Board snapshot round-trip preserving ADC analog injection and POEG->GPT wiring

const std = @import("std");

const ra8 = @import("ra8");

const adc = ra8.chip.periph.adc;
const Board = ra8.board.board.Board;
const boundary = ra8.board.boundary;
const custom_part = ra8.board.custom_part;
const dac = ra8.chip.periph.dac;
const elc = ra8.chip.periph.elc;
const gpio = ra8.chip.periph.gpio;
const gpt = ra8.chip.periph.gpt;
const Guest = ra8.chip.core.cpu.memory.guest.Guest;
const icu = ra8.chip.periph.icu;
const poeg = ra8.chip.periph.poeg;
const snapshot = ra8.board.snapshot;
const Store = ra8.chip.core.cpu.memory.store.Store;
const wiring = ra8.board.wiring;

fn initRa8d2Board(store: *Store) !*Board {
    const board = try std.testing.allocator.create(Board);
    board.* = Board.init(std.testing.allocator);
    try wiring.attachBlocks(board, .{ .store = store });
    return board;
}

fn freeBoard(board: *Board) void {
    board.deinit();
    std.testing.allocator.destroy(board);
}

fn enrolAdcSlot(conv: *adc.Adc, slot: usize, group: u32, source: u32, fmt: adc.scan.Format) void {
    const word = (source << adc.scan.chcr.cnvcs_shift) | (group + adc.scan.chcr.sgsel_base);
    conv.write(adc.slotAddress(slot), 4, word);
    const fmt_off = adc.off.addopcrc0 + @as(u32, @intCast(slot)) * adc.limits.slot_stride;
    conv.write(adc.win_base + fmt_off, 4, @as(u32, @backingInt(fmt)) << adc.scan.opcrc.adprc_shift);
}

test "POEG SSF and GTETRGn pin fault disable GPT outputs, surface in readPwm, and raise POEG IRQs" {
    var store = try Store.initFor(null, ra8.chip.core.machine.catalog.ra8d2.memory);
    defer store.deinit();
    const core: Guest = .{ .store = &store };
    const board = try initRa8d2Board(&store);
    defer freeBoard(board);

    // Configure GPT ch0 on POEG group 0 (OADF=Hi-Z) and GPT ch1 on POEG group 2 (OADF=low, OBDF=high).
    const ch0 = gpt.win_base;
    const ch1 = gpt.win_base + gpt.stride;
    board.pwm.write(ch0 + gpt.off.gtpr, 4, 1000);
    board.pwm.write(ch0 + gpt.match.off.gtccra, 4, 300);
    board.pwm.write(ch0 + gpt.poeg_link.off.gtior, 4, @as(u32, 1) << gpt.poeg_link.field.oadf_shift);
    board.pwm.write(ch0 + gpt.off.gtstr, 4, 0b11);

    board.pwm.write(ch1 + gpt.off.gtpr, 4, 1000);
    board.pwm.write(ch1 + gpt.match.off.gtccra, 4, 500);
    board.pwm.write(ch1 + gpt.match.off.gtccrb, 4, 250);
    const ch1_gtior: u32 = (@as(u32, 2) << gpt.poeg_link.field.oadf_shift) |
        (@as(u32, 3) << gpt.poeg_link.field.obdf_shift);
    board.pwm.write(ch1 + gpt.poeg_link.off.gtior, 4, ch1_gtior);
    board.pwm.write(ch1 + gpt.poeg_link.off.gtintad, 4, @as(u32, 2) << gpt.poeg_link.field.grp_shift);

    // Map POEG_GROUPA (0x0D7) and POEG_GROUPC (0x0D9) to ICU slots 0 and 1.
    board.events.links[0] = poeg.event.group_a;
    board.events.links[1] = poeg.event.group_c;

    // Software stop on group 0 disables ch0 -> Hi-Z and raises POEG_GROUPA.
    board.shutoff.write(poeg.groupAddress(0), 4, poeg.field.ssf);
    try boundary.tick(board, core, 100);
    const pwm0 = try custom_part.hooks.readPwmChannel(&board.pwm, 0);
    try std.testing.expect(pwm0.output_disabled);
    try std.testing.expectEqual(gpt.poeg_link.DisableMode.hi_z, pwm0.disable_mode_a);
    try std.testing.expectEqual(@as(u16, 0), pwm0.duty_a_permille);
    try std.testing.expect((board.events.links[0] & icu.field.ir) != 0);
    try std.testing.expectEqual(@as(u32, 0), board.events.links[1] & icu.field.ir);

    // GTETRG2 pin fault with PIDE enabled disables ch1 -> low/high and raises POEG_GROUPC.
    board.shutoff.write(poeg.groupAddress(2), 4, poeg.field.pide);
    board.shutoff.setPin(2, true);
    try boundary.tick(board, core, 100);
    const pwm1 = try custom_part.hooks.readPwmChannel(&board.pwm, 1);
    try std.testing.expect(pwm1.output_disabled);
    try std.testing.expectEqual(@as(u2, 2), pwm1.poeg_group);
    try std.testing.expectEqual(gpt.poeg_link.DisableMode.low, pwm1.disable_mode_a);
    try std.testing.expectEqual(gpt.poeg_link.DisableMode.high, pwm1.disable_mode_b);
    try std.testing.expectEqual(@as(u16, 0), pwm1.duty_a_permille);
    try std.testing.expectEqual(@as(u16, 1000), pwm1.duty_b_permille);
    try std.testing.expect((board.events.links[1] & icu.field.ir) != 0);
}

test "CustomPart ADC injection survives scans and snapshot round-trip preserves ADC/POEG wiring" {
    var store = try Store.initFor(null, ra8.chip.core.machine.catalog.ra8d2.memory);
    defer store.deinit();
    const core: Guest = .{ .store = &store };
    const board = try initRa8d2Board(&store);
    defer freeBoard(board);

    const injected = try custom_part.hooks.injectAdcMillivoltsOn(&board.adc, 3, 1980, 3300, 12);
    enrolAdcSlot(&board.adc, 3, 2, 3, .bits12);
    board.adc.write(adc.win_base + adc.off.adsger, 4, 1 << 2);
    board.adc.write(adc.win_base + adc.off.adintcr, 4, 1 << 2);
    board.events.links[4] = adc.event.adi(2);

    board.adc.write(adc.startAddress(2), 4, adc.field.adst);
    try boundary.tick(board, core, 100);
    try std.testing.expectEqual(injected, try custom_part.hooks.readAdcCodeOn(&board.adc, 3));
    try std.testing.expect((board.events.links[4] & icu.field.ir) != 0);

    // Snapshot round-trip keeps injected analog store and POEG -> GPT attachment live.
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try ra8.snapshot.file.writeHeader(&out.writer);
    try snapshot.board.save(board, &out.writer);

    const restored = try initRa8d2Board(&store);
    defer freeBoard(restored);
    try snapshot.board.load(restored, out.written());
    restored.adc.write(adc.startAddress(2), 4, adc.field.adst);
    try std.testing.expectEqual(injected, try custom_part.hooks.readAdcCodeOn(&restored.adc, 3));

    restored.shutoff.write(poeg.groupAddress(0), 4, poeg.field.ssf);
    try std.testing.expect(restored.pwm.outputState(0).outputDisabled());
}

test "RA8E1 profile dispatches ELSR8..11 ADC links and ELSR0..7 GPT links" {
    var store = try Store.initFor(null, ra8.chip.core.machine.catalog.ra8e1.memory);
    defer store.deinit();
    const core: Guest = .{ .store = &store };
    const board = try std.testing.allocator.create(Board);
    defer freeBoard(board);
    board.* = Board.init(std.testing.allocator);
    board.machine = &ra8.chip.core.machine.catalog.ra8e1;
    try wiring.attachBlocks(board, core);

    board.links.write(elc.win_base + elc.off.elcr, 1, elc.field.elcon);
    board.links.write(elc.linkAddress(elc.target.slot.gpt_b), 2, 0x0C1);
    board.links.write(elc.linkAddress(elc.target.slot.ra8e1_adc0), 2, 0x0C1);
    board.links.write(elc.linkAddress(elc.target.slot.dac1), 2, 0x0C1);
    board.links.write(elc.linkAddress(elc.target.slot.port2), 2, 0x0C1);

    const ch3 = gpt.win_base + 3 * gpt.stride;
    board.pwm.write(ch3 + gpt.poeg_link.off.gtssr, 4, @as(u32, 1) << (gpt.poeg_link.field.elc_shift + 1));

    enrolAdcSlot(&board.adc, 0, 0, 0, .bits12);
    _ = board.adc.injectCode(0, 0x0444);
    board.adc.write(adc.win_base + adc.off.adsger, 4, 1 << 0);
    board.adc.write(adc.win_base + adc.off.adtrgenr, 4, 1 << 0);
    board.adc.write(adc.adtrgelcAddress(0), 4, 1 << 0);

    board.analog.write(dac.channelAddress(1) + dac.off_dacr0, 4, dac.field.dacen);
    board.analog.write(dac.channelAddress(1) + dac.off_dadr, 2, 0x0555);
    board.pins.applyWrite(gpio.regAddress(2, gpio.pcntr1), 4, 0x0000_0004);
    board.pins.applyWrite(gpio.regAddress(2, gpio.pcntr4), 4, 0x0000_0004);

    try boundary.raise(board, core, 0x0C1);
    try std.testing.expect(board.pwm.channels[3].running());
    try std.testing.expectEqual(@as(u32, 1), board.adc.scans);
    try std.testing.expectEqual(@as(u32, 0x0444), board.adc.read(adc.win_base + adc.off.addr0, 4));
    try std.testing.expectEqual(@as(u32, 1), board.analog.channels[1].elc_triggers);
    try std.testing.expect(board.pins.pinLevel(2, 2));
}
