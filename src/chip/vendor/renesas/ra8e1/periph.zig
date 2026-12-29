//! RA8E1-specific on-chip peripheral composition (`ADC120`/`ADC121`+`TSN_CAL`,
//! `DAC12`, `ETHERC0`/`EDMAC0`, and `FACI_HP`).
const std = @import("std");

const adc12 = @import("adc12.zig");
const Bounded = @import("../../../core/bounded.zig").Bounded;
const dac12 = @import("dac12.zig");
const etherc = @import("etherc.zig");
const faci = @import("faci.zig");
const Guest = @import("../../../core/cpu/memory/guest/guest.zig").Guest;
const registry = @import("../../../periph/registry.zig");

pub const Due = Bounded(u16, 2);

pub const State = struct {
    adc0: adc12.Adc12 = adc12.Adc12.init(adc12.adc0_base, adc12.event.adc0_scan_end),
    adc1: adc12.Adc12 = adc12.Adc12.init(adc12.adc1_base, adc12.event.adc1_scan_end),
    tsn_cal: adc12.TsnCal = .{},
    dac12: dac12.Dac12 = dac12.Dac12.init(),
    etherc: etherc.Etherc = etherc.Etherc.init(),
    faci: faci.Faci = faci.Faci.init(),

    pub fn attach(self: *State, bus: *registry.Bus, memory: Guest) registry.Error!void {
        self.faci.memory = memory;
        try bus.add(self.adc0.block("RA8E1 ADC120"));
        try bus.add(self.adc1.block("RA8E1 ADC121"));
        try bus.add(self.tsn_cal.block());
        try bus.add(self.dac12.block());
        try bus.add(self.etherc.edmacBlock());
        try bus.add(self.etherc.ethercBlock());
        try bus.add(self.faci.cmdBlock());
        try bus.add(self.faci.regBlock());
    }

    pub fn dueEvents(self: *State) Due {
        var due = Due{};
        for (self.adc0.dueEvents().constSlice()) |ev| {
            due.appendAssumeCapacity(ev);
        }
        for (self.adc1.dueEvents().constSlice()) |ev| {
            due.appendAssumeCapacity(ev);
        }
        return due;
    }
};

test "RA8E1 State aggregates ADC120 and ADC121 scan-end events" {
    var state: State = .{};
    state.adc0.write(adc12.adc0_base + adc12.off.adcsr, 2, adc12.field.adst | adc12.field.adie);
    state.adc1.write(adc12.adc1_base + adc12.off.adcsr, 2, adc12.field.adst | adc12.field.adie);
    const due = state.dueEvents();
    try std.testing.expectEqual(@as(usize, 2), due.len);
    try std.testing.expectEqual(adc12.event.adc0_scan_end, due.get(0));
    try std.testing.expectEqual(adc12.event.adc1_scan_end, due.get(1));
}
