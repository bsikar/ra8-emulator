//! Tests for src/chip/periph/eth/coma.zig.
const std = @import("std");
const ra8 = @import("ra8");
const coma = ra8.chip.periph.eth.coma;

fn reg(unit: *const coma.Coma, offset: u32) u32 {
    return unit.base + offset;
}

test "a block nothing touched stays out of the report" {
    const unit: coma.Coma = .{};
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0x403C_9000), unit.base);
}

test "the driver's RR pulse counts one reset and leaves RRC 0" {
    var unit: coma.Coma = .{};
    unit.write(reg(&unit, coma.off.rrc), 4, coma.bit.rr);
    unit.write(reg(&unit, coma.off.rrc), 4, 0);
    try std.testing.expectEqual(@as(u32, 1), unit.resets);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reg(&unit, coma.off.rrc), 4));
    try std.testing.expect(!unit.quiet());
}

test "holding RR high is one reset, not one per store" {
    var unit: coma.Coma = .{};
    unit.write(reg(&unit, coma.off.rrc), 4, coma.bit.rr);
    unit.write(reg(&unit, coma.off.rrc), 4, coma.bit.rr);
    try std.testing.expectEqual(@as(u32, 1), unit.resets);
}

test "RCEC reads back and reports the switch clock" {
    var unit: coma.Coma = .{};
    try std.testing.expect(!unit.clockEnabled());
    unit.write(reg(&unit, coma.off.rcec), 4, coma.bit.rce | coma.bit.ace_mask);
    try std.testing.expect(unit.clockEnabled());
    try std.testing.expectEqual(@as(u32, 0x0001_007F), unit.read(reg(&unit, coma.off.rcec), 4));
}

test "RIC reads back what was written" {
    var unit: coma.Coma = .{};
    unit.write(reg(&unit, coma.off.ric), 4, 0x5);
    try std.testing.expectEqual(@as(u32, 0x5), unit.read(reg(&unit, coma.off.ric), 4));
}

test "the block puts RRC on the bus" {
    var bus = ra8.chip.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit: coma.Coma = .{};
    try bus.add(unit.block());
    bus.write(0x403C_9004, 4, 1);
    try std.testing.expectEqual(@as(u32, 1), unit.resets);
}

test "RCEC sets bits monotonically and RCDC clears them" {
    var unit: coma.Coma = .{};
    const rcec_addr = reg(&unit, coma.off.rcec);
    const rcdc_addr = reg(&unit, coma.off.rcdc);

    // ACE0 without RCE keeps agent 0 internally disabled (HUM Ch 31.3.1.3).
    unit.write(rcec_addr, 4, 1 << 0);
    try std.testing.expect(!unit.clockEnabled());
    try std.testing.expect(!unit.agentClockEnabled(0));

    // Enabling RCE retains ACE0 and enables agent 0 without enabling agent 1.
    unit.write(rcec_addr, 4, coma.bit.rce);
    try std.testing.expect(unit.clockEnabled());
    try std.testing.expect(unit.agentClockEnabled(0));
    try std.testing.expect(!unit.agentClockEnabled(1));

    // Writing 0 to RCEC does not clear enabled clocks.
    unit.write(rcec_addr, 4, 0);
    try std.testing.expect(unit.agentClockEnabled(0));

    // RCDC clears individual agent clocks and reads back as 0.
    unit.write(rcdc_addr, 4, 1 << 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(rcdc_addr, 4));
    try std.testing.expect(unit.clockEnabled());
    try std.testing.expect(!unit.agentClockEnabled(0));

    // Re-enable ACE0 then clear RCE via RCDC.RCD; agent clock stops.
    unit.write(rcec_addr, 4, 1 << 0);
    try std.testing.expect(unit.agentClockEnabled(0));
    unit.write(rcdc_addr, 4, coma.bit.rce);
    try std.testing.expect(!unit.clockEnabled());
    try std.testing.expect(!unit.agentClockEnabled(0));
}
