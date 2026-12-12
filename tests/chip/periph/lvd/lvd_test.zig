//! PVD: comparator against the board rail, td(E-A) stabilization, DET clear
//! polarity, PVDLVL/PVDE write rules, and PVDLR locking.
const std = @import("std");
const ra8 = @import("ra8");

const lvd = ra8.chip.periph.lvd;

const pvd1: u2 = 0;
const pvd4: u2 = 2;

/// 2.80 V encoding (under the 3.3 V board rail).
const lvl_healthy: u8 = 0x09;
/// 3.86 V encoding (above the 3.3 V board rail).
const lvl_above_rail: u8 = 0x03;

/// Follow the HUM Table 8.4 sequence: program level with PVDE=0, enable PVDE,
/// wait td(E-A), then enable CMPE.
fn armChannel(unit: *lvd.Lvd, ch: u2, edge: lvd.Edge, level: u8) void {
    if (ch < 2) unit.write(lvd.at(ch, .cr1), 1, @backingInt(edge));
    unit.write(lvd.at(ch, .cmpcr), 1, level);
    unit.write(lvd.at(ch, .cmpcr), 1, lvd.compare.enable | level);
    unit.tickFor(lvd.stabilize_ns);
    unit.write(lvd.at(ch, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe);
}

test "the threshold table only answers for the encodings HUM allows" {
    try std.testing.expectEqual(@as(?u16, null), lvd.detectVoltage(0x02));
    try std.testing.expectEqual(@as(?u16, null), lvd.detectVoltage(0x10));
    try std.testing.expectEqual(@as(?u16, 3860), lvd.detectVoltage(lvd.level_min));
    try std.testing.expectEqual(@as(?u16, 1710), lvd.detectVoltage(lvd.level_max));
    try std.testing.expectEqual(@as(?u16, 2800), lvd.detectVoltage(0x09));
}

test "a monitor that was never enabled reports no monitor, not a healthy rail" {
    var unit = lvd.Lvd.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.at(pvd1, .sr), 1));
    try std.testing.expectEqual(@as(u32, lvd.compare.reset), unit.read(lvd.at(pvd1, .cmpcr), 1));
}

test "a threshold under the rail reads MON above with DET clear after td(E-A)" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .fall, lvl_healthy);
    try std.testing.expectEqual(@as(u32, lvd.status.mon), unit.read(lvd.at(pvd1, .sr), 1));
    try std.testing.expectEqual(@as(u32, 0), unit.channels[pvd1].premature_cmpe);
}

test "a threshold over the rail reads MON below" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .fall, lvl_above_rail);
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.at(pvd1, .sr), 1));
}

test "enabling the detector after td(E-A) is a baseline, not a crossing" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .both, lvl_above_rail);
    try std.testing.expect(!unit.channels[pvd1].det);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[pvd1].crossings);
}

test "premature CMPE=1 before td(E-A) latches startup DET on monitor channel" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr1), 1, @backingInt(lvd.Edge.both));
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvl_healthy);
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvd.compare.enable | lvl_healthy);
    unit.tickFor(lvd.stabilize_ns - 1);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe);
    try std.testing.expect(unit.channels[pvd1].det);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[pvd1].premature_cmpe);
    try std.testing.expectEqual(@as(u32, lvd.status.det), unit.read(lvd.at(pvd1, .sr), 1));
    // Once the final nanosecond passes, MON reflects the live rail while DET stays latched.
    unit.tickFor(1);
    try std.testing.expectEqual(
        @as(u32, lvd.status.det | lvd.status.mon),
        unit.read(lvd.at(pvd1, .sr), 1),
    );
}

test "prohibited PVDLVL=0x00 and simultaneous PVDLVL+PVDE writes are rejected" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cmpcr), 1, 0x00);
    try std.testing.expectEqual(@as(u32, lvd.compare.reset), unit.read(lvd.at(pvd1, .cmpcr), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[pvd1].reserved_level);

    unit.write(lvd.at(pvd1, .cmpcr), 1, lvd.compare.enable | lvl_healthy);
    try std.testing.expectEqual(@as(u32, lvd.compare.reset), unit.read(lvd.at(pvd1, .cmpcr), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.fields.levels);

    // Legal two-step enable followed by illegal live threshold change.
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvl_healthy);
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvd.compare.enable | lvl_healthy);
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvd.compare.enable | lvl_above_rail);
    try std.testing.expectEqual(
        @as(u32, lvd.compare.enable | lvl_healthy),
        unit.read(lvd.at(pvd1, .cmpcr), 1),
    );
    try std.testing.expectEqual(@as(u32, 2), unit.fields.levels);
}

test "a rail dip past Vdet latches DET on a fall monitor" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .fall, lvl_healthy);
    unit.setRail(2500);
    try std.testing.expectEqual(@as(u32, lvd.status.det), unit.read(lvd.at(pvd1, .sr), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[pvd1].crossings);
}

test "a rise monitor ignores a dip below Vdet and latches on recovery" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .rise, lvl_healthy);
    unit.setRail(2500);
    try std.testing.expect(!unit.channels[pvd1].det);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[pvd1].crossings);
    unit.setRail(3300);
    try std.testing.expect(unit.channels[pvd1].det);
    try std.testing.expectEqual(@as(u32, 2), unit.channels[pvd1].crossings);
}

test "DET is write-0-to-clear and a write of 1 clears nothing" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .both, lvl_healthy);
    unit.setRail(2500);
    unit.write(lvd.at(pvd1, .sr), 1, lvd.status.det);
    try std.testing.expect(unit.channels[pvd1].det);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[pvd1].refused_clears);
    unit.write(lvd.at(pvd1, .sr), 1, 0);
    try std.testing.expect(!unit.channels[pvd1].det);
}

test "a reserved PVDLVL encoding leaves no comparator behind" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvd.compare.enable | 0x1F);
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.at(pvd1, .sr), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[pvd1].reserved_level);
}

test "clearing PVDE takes the monitor back off" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .both, lvl_healthy);
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvl_healthy);
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.at(pvd1, .sr), 1));
}

test "CR0 reads back the series-specific reserved bit set" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.rie);
    const value = unit.read(lvd.at(pvd1, .cr0), 1);
    try std.testing.expectEqual(@as(u32, lvd.control.rie | lvd.control.m_marker), value);
}

test "CR1 masks out reserved upper bits" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr1), 1, 0xFF);
    try std.testing.expectEqual(@as(u32, lvd.irq.writable), unit.read(lvd.at(pvd1, .cr1), 1));
}

test "FCR keeps only RHSEL, and only once RI arms the reset path" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.ri);
    unit.write(lvd.at(pvd1, .fcr), 1, 0xFE);
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.at(pvd1, .fcr), 1));
    unit.write(lvd.at(pvd1, .fcr), 1, 0xFF);
    try std.testing.expectEqual(@as(u32, lvd.hysteresis.rhsel), unit.read(lvd.at(pvd1, .fcr), 1));
}

test "RHSEL = 1 is refused while RI is clear" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .fcr), 1, lvd.hysteresis.rhsel);
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.at(pvd1, .fcr), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.bands.bands);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.ri);
    unit.write(lvd.at(pvd1, .fcr), 1, lvd.hysteresis.rhsel);
    try std.testing.expectEqual(@as(u32, lvd.hysteresis.rhsel), unit.read(lvd.at(pvd1, .fcr), 1));
}

test "RN = 1 is refused while RHSEL is set, and the other CR0 bits still land" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.ri);
    unit.write(lvd.at(pvd1, .fcr), 1, lvd.hysteresis.rhsel);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.ri | lvd.control.rn | lvd.control.rie);
    const cr0 = unit.read(lvd.at(pvd1, .cr0), 1);
    try std.testing.expectEqual(@as(u32, 0), cr0 & lvd.control.rn);
    try std.testing.expectEqual(@as(u32, lvd.control.rie), cr0 & lvd.control.rie);
    try std.testing.expectEqual(@as(u32, 1), unit.bands.negations);
}

test "an n-series channel is gated by neither rule" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.pvdlr_at, 1, 0);
    unit.write(lvd.at(pvd4, .fcr), 1, lvd.hysteresis.rhsel);
    try std.testing.expectEqual(@as(u32, lvd.hysteresis.rhsel), unit.read(lvd.at(pvd4, .fcr), 1));
    try std.testing.expect(unit.bands.quiet());
}

test "PVDLR locks the reset-only channels out of reset" {
    var unit = lvd.Lvd.init();
    try std.testing.expectEqual(@as(u32, lvd.lock.bit), unit.read(lvd.pvdlr_at, 1));
    unit.write(lvd.at(pvd4, .cmpcr), 1, lvl_healthy);
    try std.testing.expectEqual(@as(u32, lvd.compare.reset), unit.read(lvd.at(pvd4, .cmpcr), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped);
}

test "one write of zero to PVDLR releases the lock" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.pvdlr_at, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.pvdlr_at, 1));
    unit.write(lvd.at(pvd4, .cmpcr), 1, lvl_healthy);
    unit.write(lvd.at(pvd4, .cmpcr), 1, lvd.compare.enable | lvl_healthy);
    try std.testing.expectEqual(@as(u32, lvd.compare.enable | lvl_healthy), unit.read(lvd.at(pvd4, .cmpcr), 1));
    try std.testing.expectEqual(@as(u32, 0), unit.dropped);
}

test "a second PVDLR write re-locks for good, even another zero" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.pvdlr_at, 1, 0);
    unit.write(lvd.pvdlr_at, 1, 0);
    try std.testing.expectEqual(@as(u32, lvd.lock.bit), unit.read(lvd.pvdlr_at, 1));
    unit.write(lvd.at(pvd4, .cr0), 1, lvd.control.rie);
    try std.testing.expectEqual(@as(u32, lvd.control.n_marker), unit.read(lvd.at(pvd4, .cr0), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped);
}

test "the lock never gates the monitor channels" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvl_healthy);
    try std.testing.expectEqual(@as(u32, lvl_healthy), unit.read(lvd.at(pvd1, .cmpcr), 1));
    try std.testing.expectEqual(@as(u32, 0), unit.dropped);
}

test "a reset-only channel has no status register to latch" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.pvdlr_at, 1, 0);
    armChannel(&unit, pvd4, .both, lvl_healthy);
    unit.setRail(2500);
    try std.testing.expect(!unit.channels[pvd4].det);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[pvd4].crossings);
}

test "the gaps inside each window read zero instead of aliasing a neighbour" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvl_healthy);
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.control_base + 0x08, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(lvd.filter_base + 0x08, 1));
}

test "a halfword read of the status window assembles both channels" {
    var unit = lvd.Lvd.init();
    armChannel(&unit, pvd1, .fall, lvl_healthy);
    const pair = unit.read(lvd.status_base, 2);
    try std.testing.expectEqual(@as(u32, lvd.irq.idtsel & 1), pair & 0xFF);
    try std.testing.expectEqual(@as(u32, lvd.status.mon), pair >> 8);
}

test "an untouched block stays out of the report" {
    var unit = lvd.Lvd.init();
    try std.testing.expect(unit.quiet());
    unit.write(lvd.at(pvd1, .cmpcr), 1, lvl_healthy);
    try std.testing.expect(!unit.quiet());
}

test "armed says whether a latch would reach the CPU" {
    var unit = lvd.Lvd.init();
    try std.testing.expect(!unit.channels[pvd1].armed());
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.rie | lvd.control.cmpe);
    try std.testing.expect(unit.channels[pvd1].armed());
    unit.write(lvd.pvdlr_at, 1, 0);
    unit.write(lvd.at(pvd4, .cr0), 1, lvd.control.rie);
    try std.testing.expect(!unit.channels[pvd4].armed());
}

test "the divider lands while DFDIS is set, which is the driver order" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis | 0x20);
    const value = unit.read(lvd.at(pvd1, .cr0), 1) & lvd.control.fsamp;
    try std.testing.expectEqual(@as(u32, 0x20), value);
    try std.testing.expectEqual(@as(u32, 0), unit.fields.filters);
}

test "the divider is refused while the filter runs, and the run says so" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis | 0x10);
    unit.write(lvd.at(pvd1, .cr0), 1, 0x10);
    unit.write(lvd.at(pvd1, .cr0), 1, 0x20 | lvd.control.rie);
    const value = unit.read(lvd.at(pvd1, .cr0), 1);
    try std.testing.expectEqual(@as(u32, 0x10), value & lvd.control.fsamp);
    try std.testing.expectEqual(@as(u32, lvd.control.rie), value & lvd.control.rie);
    try std.testing.expectEqual(@as(u32, 1), unit.fields.filters);
    try std.testing.expect(!unit.quiet());
}

test "a CR0 read-modify-write that keeps the divider is not a refusal" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis | 0x30);
    unit.write(lvd.at(pvd1, .cr0), 1, 0x30);
    unit.write(lvd.at(pvd1, .cr0), 1, 0x30 | lvd.control.rie);
    try std.testing.expectEqual(@as(u32, 0), unit.fields.filters);
}

test "setting DFDIS and moving FSAMP in one store is still a refusal" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis | 0x20);
    try std.testing.expectEqual(
        @as(u32, 0),
        unit.read(lvd.at(pvd1, .cr0), 1) & lvd.control.fsamp,
    );
    try std.testing.expectEqual(@as(u32, 1), unit.fields.filters);
}

test "an n-series channel is gated the same way once PVDLR is released" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.pvdlr_at, 1, 0);
    unit.write(lvd.at(pvd4, .cr0), 1, lvd.control.dfdis);
    unit.write(lvd.at(pvd4, .cr0), 1, lvd.control.dfdis | 0x10);
    unit.write(lvd.at(pvd4, .cr0), 1, 0x10);
    unit.write(lvd.at(pvd4, .cr0), 1, 0x30);
    try std.testing.expectEqual(
        @as(u32, 0x10),
        unit.read(lvd.at(pvd4, .cr0), 1) & lvd.control.fsamp,
    );
    try std.testing.expectEqual(@as(u32, 1), unit.fields.filters);
}
