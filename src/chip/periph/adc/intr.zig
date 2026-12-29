//! ADINTCR: the scan-end interrupt enable, which is why a scan that ran can
//! still owe the core nothing.
//!
//! ADINTCR sits at +0x005C in the ADC_B window (ra8_hal/regs/adc_b.zig
//! `ra8_adc_b_off_adintcr`, HUM Ch 53.2.2.6 "Scan End Interrupt Enable
//! Register" p 3327). A scan-end event only reaches the ICU when this
//! register says the interrupt is enabled; with it clear the conversion
//! still happens, the results still land, and nothing is raised.
//!
//! That is not a corner: the in-tree driver writes ADINTCR = 0 in
//! `ra8_adc_init`, again in `ra8_adc_init_configured`, and again in
//! `ra8_adc_deinit`, so every polling image the HAL
//! brings up runs with scan-end interrupts off. A model that raises the
//! event anyway hands those images an interrupt silicon never gives them,
//! and an image that links the event and polls IELSR.IR sees a flag latch
//! that a bench run leaves clear.
//!
//! NOT MODELLED, AND NOT GUESSED: which bit is which group. Neither tree
//! carries a bit table for this register. Its siblings across the block name
//! theirs (ADSGER SGREn[8:0], ADTRGENR STTRGENn[8:0], ADSYSTR ADSYSTn[8:0]),
//! ADINTCR does not, and a per-group bit inferred from the neighbours would
//! be an invention about silicon rather than a reading of it. So the one
//! thing the register is read for here is the one thing that holds whatever
//! the layout turns out to be: all-zero enables no group, and anything else
//! is taken as enabled. A later slice with the table in hand narrows it to
//! the group that scanned.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Where the register lives inside the ADC_B window.
pub const off_adintcr: u32 = 0x005C;

/// Bit mask covering ADIE0..ADIE8 (HUM Ch 53.2.2.6, bits 8:0).
pub const group_mask: u32 = 0x0000_01FF;

/// Whether any scan-end interrupt bit in ADINTCR is enabled.
pub fn enabled(adintcr: u32) bool {
    return (adintcr & group_mask) != 0;
}

/// Whether scan group `group` (0..8) has its ADIE bit set in ADINTCR.
pub fn enabledForGroup(adintcr: u32, group: u32) bool {
    if (group >= 9) return false;
    return (adintcr & (@as(u32, 1) << @intCast(group))) != 0;
}

const adc = chip_root.periph.adc;

const intr = @This();

const scan = chip_root.periph.adc.scan;

fn unit() adc.Adc {
    return adc.Adc.init();
}

/// Enrol a slot the way a driver does (1-based SGSEL), then enable its group.
fn arm(block: *adc.Adc, slot: usize, group: u5) void {
    const word = (@as(u32, 1) << scan.chcr.cnvcs_shift) | (@as(u32, group) + scan.chcr.sgsel_base);
    block.write(adc.slotAddress(slot), 4, word);
    const current = block.read(adc.win_base + adc.off.adsger, 4);
    block.write(adc.win_base + adc.off.adsger, 4, current | (@as(u32, 1) << group));
}

fn start(block: *adc.Adc, group: usize) void {
    block.write(adc.startAddress(group), 4, adc.field.adst);
}

fn enableInterrupt(block: *adc.Adc, value: u32) void {
    block.write(adc.win_base + adc.off.adintcr, 4, value);
}

test "a cleared ADINTCR enables nothing" {
    try std.testing.expect(!intr.enabled(0));
}

test "any set bit is taken as enabled" {
    try std.testing.expect(intr.enabled(1));
    try std.testing.expect(intr.enabled(0x0000_0100));
}

test "a scan with ADINTCR clear converts and raises nothing" {
    var block = unit();
    arm(&block, 0, 1);
    start(&block, 1);

    try std.testing.expectEqual(@as(u32, 1), block.scans);
    try std.testing.expectEqual(@as(u32, 1), block.converted);
    try std.testing.expectEqual(@as(u32, 1), block.masked);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);
}

test "the same scan raises once the interrupt is enabled" {
    var block = unit();
    arm(&block, 0, 1);
    enableInterrupt(&block, 0x0000_0002);
    start(&block, 1);

    try std.testing.expectEqual(@as(u32, 0), block.masked);
    const due = block.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(adc.event.adi(1), due.get(0));
}

test "the event is offered once and only once" {
    var block = unit();
    arm(&block, 0, 0);
    enableInterrupt(&block, 0x0000_0001);
    start(&block, 0);

    try std.testing.expectEqual(@as(usize, 1), block.dueEvents().len);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);
}

test "disabling the interrupt again stops the next scan raising" {
    var block = unit();
    arm(&block, 0, 1);
    enableInterrupt(&block, 0x0000_0002);
    start(&block, 1);
    _ = block.dueEvents();

    enableInterrupt(&block, 0);
    start(&block, 1);
    try std.testing.expectEqual(@as(u32, 2), block.scans);
    try std.testing.expectEqual(@as(u32, 1), block.masked);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);
}

test "a start refused for a disabled group is not counted as masked" {
    var block = unit();
    start(&block, 3);
    try std.testing.expectEqual(@as(u32, 1), block.refused_disabled);
    try std.testing.expectEqual(@as(u32, 0), block.masked);
}

test "ADINTCR reads back what was written" {
    var block = unit();
    enableInterrupt(&block, 0x0000_01FF);
    try std.testing.expectEqual(
        @as(u32, 0x0000_01FF),
        block.read(adc.win_base + adc.off.adintcr, 4),
    );
}

test "enabledForGroup gates each scan group independently via ADIE0..ADIE8" {
    try std.testing.expect(intr.enabledForGroup(1 << 0, 0));
    try std.testing.expect(!intr.enabledForGroup(1 << 0, 1));
    try std.testing.expect(intr.enabledForGroup(1 << 8, 8));
    try std.testing.expect(!intr.enabledForGroup(0xFFFF_FFFF, 9));

    var block = unit();
    arm(&block, 0, 2);
    enableInterrupt(&block, 1 << 1);
    start(&block, 2);
    try std.testing.expectEqual(@as(u32, 1), block.masked);
    try std.testing.expectEqual(@as(usize, 0), block.dueEvents().len);

    enableInterrupt(&block, 1 << 2);
    start(&block, 2);
    const due = block.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(adc.event.adi(2), due.get(0));
}
