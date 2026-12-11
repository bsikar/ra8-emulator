//! Covers src/chip/periph/adc/tsn_ctrl.zig: TSCR (0x4023_5000) TSEN/TSOE bits
//! and MSTPD22 gating on the peripheral bus.
const std = @import("std");
const ra8 = @import("ra8");

const adc = ra8.chip.periph.adc;
const mstp = ra8.chip.periph.mstp;
const periph = ra8.chip.periph.registry;
const tsn_ctrl = adc.tsn_ctrl;

test "TSCR resets to zero and retains only TSEN and TSOE" {
    var ctrl = tsn_ctrl.TsnCtrl.init();
    try std.testing.expect(ctrl.quiet());
    try std.testing.expect(!ctrl.enabled());
    try std.testing.expect(!ctrl.outputEnabled());
    try std.testing.expectEqual(@as(u32, 0), ctrl.read(tsn_ctrl.win_base, 1));

    ctrl.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.tsen);
    try std.testing.expect(ctrl.enabled());
    try std.testing.expect(!ctrl.outputEnabled());
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.tsen), ctrl.read(tsn_ctrl.win_base, 1));

    ctrl.write(tsn_ctrl.win_base, 1, 0xFF);
    try std.testing.expect(ctrl.outputEnabled());
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.all), ctrl.read(tsn_ctrl.win_base, 1));

    ctrl.write(tsn_ctrl.win_base, 1, 0);
    try std.testing.expect(ctrl.quiet());
}

test "TSN block attaches on the bus behind MSTPD22 with zero unmodelled registers" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var modules = mstp.Mstp{};
    var unit = adc.Adc.init();
    try bus.add(modules.block());
    bus.gate = modules.gate();
    try bus.add(unit.tsnBlock());

    // Stopped under MSTPD22: writes drop and reads return zero.
    bus.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.all);
    try std.testing.expectEqual(@as(u32, 0), bus.read(tsn_ctrl.win_base, 1));
    try std.testing.expectEqual(@as(u32, 1), modules.gated_writes);

    // Clear MSTPD22 (MSTPCRD bit 22) to ungate TSN.
    bus.write(mstp.win_base + 12, 4, mstp.reset_rest & ~(@as(u32, 1) << 22));
    bus.write(tsn_ctrl.win_base, 1, tsn_ctrl.field.tsen | tsn_ctrl.field.tsoe);
    try std.testing.expectEqual(@as(u32, tsn_ctrl.field.all), bus.read(tsn_ctrl.win_base, 1));
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
}
