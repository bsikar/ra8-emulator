//! Board-level ELC ELSR[n] event dispatch to downstream peripherals (RA8EMU-1588).
//!
//! Keeps `boundary.zig` compact while routing conducted ELC link hits to GPT
//! start/stop/clear, ADC_B hardware scan group triggers, DAC_B conversions,
//! POEG shutoff triggers, and IOPORT event outputs without CPU intervention.

const std = @import("std");

const chip = @import("ra8_chip");

const Board = @import("board.zig").Board;
const boundary = @import("boundary.zig");
const wiring = @import("wiring.zig");

const elc = chip.periph.elc;
const Guest = chip.core.cpu.memory.guest.Guest;

/// Wire POEG into GPT and attach the GPT bank onto the board bus.
pub fn attachPwm(self: *Board) !void {
    self.pwm.attachPoeg(&self.shutoff);
    try self.bus.add(self.pwm.block());
}

/// Offer `event` to POEG direct fault inputs and the ELC link table, then
/// invoke downstream peripheral callbacks for every conducted ELSR[n] slot.
pub fn dispatch(self: *Board, event: u16) void {
    self.shutoff.onHardwareEvent(event);
    const offered = self.links.conductDetailed(event);
    if (offered.arrival != .conducted) return;
    const profile: elc.target.Profile = if (self.desc().memory.resolvedPeripherals() == .ra8e1)
        .ra8e1
    else
        .ra8d2;
    for (offered.slots.constSlice()) |slot_index| {
        const hit = elc.target.resolve(profile, slot_index) orelse continue;
        applyTarget(self, hit);
    }
}

/// Conduct `event` to downstream peripherals and deliver any newly earned
/// ADC_ADI / POEG_GROUP events directly to ICU/DTC (non-recursive).
pub fn dispatchAndDrain(self: *Board, core: Guest, event: u16) !void {
    dispatch(self, event);
    for (self.adc.dueEvents().constSlice()) |ev| {
        try boundary.deliverEvent(self, core, ev);
    }
    for (self.shutoff.dueEvents().constSlice()) |ev| {
        try boundary.deliverEvent(self, core, ev);
    }
}

fn applyTarget(self: *Board, hit: elc.target.Target) void {
    switch (hit) {
        .gpt => |which| _ = self.pwm.triggerElc(which),
        .adc => |trig| _ = self.adc.triggerElc(trig),
        .dac => |ch| self.analog.triggerElc(ch),
        .ioport => |port| self.pins.triggerPortEvent(port),
        .poeg => |group| self.shutoff.trigger(group, .output_short),
        .i3c, .eswm_gptp => {},
    }
}

test "ELSR links conduct GPT0 overflow to GPT1 start, ADC scan, DAC, IOPORT, and POEG" {
    const Store = chip.core.cpu.memory.store.Store;
    const adc = chip.periph.adc;
    const dac = chip.periph.dac;
    const gpio = chip.periph.gpio;
    const gpt = chip.periph.gpt;
    const poeg = chip.periph.poeg;

    var store = try Store.initFor(null, chip.core.machine.catalog.ra8d2.memory);
    defer store.deinit();
    const core: Guest = .{ .store = &store };

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    try wiring.attachBlocks(board, core);

    // Enable ELC and link GPT0 overflow (0x0C1) to GPT_A, ADC_A0, DAC0, PORT1, and POEG_A.
    const src_event: u16 = 0x0C1;
    board.links.write(elc.win_base + elc.off.elcr, 1, elc.field.elcon);
    board.links.write(elc.linkAddress(elc.target.slot.gpt_a), 2, src_event);
    board.links.write(elc.linkAddress(elc.target.slot.adc_a0), 2, src_event);
    board.links.write(elc.linkAddress(elc.target.slot.dac0), 2, src_event);
    board.links.write(elc.linkAddress(elc.target.slot.port1), 2, src_event);
    board.links.write(elc.linkAddress(elc.target.slot.poeg_a), 2, src_event);

    // Arm GPT1 to start on ELC_GPTA (GTSSR.SSELCA bit 16), GPT2 on POEG group 0 Hi-Z.
    const ch1_base = gpt.win_base + gpt.stride;
    const ch2_base = gpt.win_base + 2 * gpt.stride;
    board.pwm.write(ch1_base + gpt.poeg_link.off.gtssr, 4, @as(u32, 1) << gpt.poeg_link.field.elc_shift);
    board.pwm.write(ch2_base + gpt.poeg_link.off.gtior, 4, @as(u32, 1) << gpt.poeg_link.field.oadf_shift);

    // Arm ADC scan group 0 on ELC trigger 0 with injected code 0x0BEE on AN003.
    const adchcr3 = (3 << adc.scan.chcr.cnvcs_shift) | (0 + adc.scan.chcr.sgsel_base);
    board.adc.write(adc.slotAddress(3), 4, adchcr3);
    board.adc.write(adc.win_base + adc.off.addopcrc0 + 3 * adc.limits.slot_stride, 4, 2 << adc.scan.opcrc.adprc_shift);
    board.adc.write(adc.win_base + adc.off.adsger, 4, 1 << 0);
    board.adc.write(adc.win_base + adc.off.adtrgenr, 4, 1 << 0);
    board.adc.write(adc.adtrgelcAddress(0), 4, 1 << 0);
    board.adc.write(adc.win_base + adc.off.adintcr, 4, 1 << 0);
    try std.testing.expect(board.adc.injectCode(3, 0x0BEE));

    // Arm DAC0 with staged code 0x0321.
    board.analog.write(dac.channelAddress(0) + dac.off_dacr0, 4, dac.field.dacen);
    board.analog.write(dac.channelAddress(0) + dac.off_dadr, 2, 0x0321);
    const dac_outputs_before = board.analog.channels[0].outputs;

    // Arm PORT1 pin 0 as output with PCNTR4.EOSR bit 0 set.
    board.pins.applyWrite(gpio.regAddress(1, gpio.pcntr1), 4, 0x0000_0001);
    board.pins.applyWrite(gpio.regAddress(1, gpio.pcntr4), 4, 0x0000_0001);

    // Route ADC_ADI0 (0x34D) and POEG_GROUPA (0x0D7) to ICU slots 0 and 1.
    board.events.links[0] = adc.event.adi(0);
    board.events.links[1] = poeg.event.group_a;

    // Start GPT0 with a short period so one tick overflows and raises 0x0C1 via boundary.
    board.pwm.write(gpt.win_base + gpt.off.gtpr, 4, 0x0010);
    board.pwm.write(gpt.win_base + gpt.off.gtstr, 4, 1);
    try boundary.tick(board, core, 1000);

    // Every downstream peripheral acted without CPU intervention:
    try std.testing.expect(board.pwm.channels[1].running());
    try std.testing.expectEqual(@as(u32, 1), board.adc.scans);
    try std.testing.expectEqual(@as(u32, 0x0BEE), board.adc.read(adc.win_base + adc.off.addr0 + 3 * 4, 4));
    try std.testing.expectEqual(dac_outputs_before + 1, board.analog.channels[0].outputs);
    try std.testing.expect(board.pins.pinLevel(1, 0));
    try std.testing.expect(board.shutoff.groupDisabled(0));
    try std.testing.expect(board.pwm.outputState(2).outputDisabled());
    try std.testing.expect((board.events.links[0] & chip.periph.icu.field.ir) != 0);
    try std.testing.expect((board.events.links[1] & chip.periph.icu.field.ir) != 0);
}
