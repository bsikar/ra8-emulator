//! PVD: the programmable voltage monitors, so a rail check reports the rail
//! and drives PVD1/2 IRQ/NMI or PVD1/2/4/5 reset requests (HUM Ch 8).
//!
//!   0x4001_E0E0 +4    PVD1CR1, PVD1SR, PVD2CR1, PVD2SR
//!   0x4001_EA58 +0x2C PVDmCMPCR and PVDmCR0 for all four channels
//!   0x4001_EB20 +0x18 PVDmFCR for all four, then PVDLR
const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;
const nmi = @import("../icu/nmi.zig");
const periph = @import("../registry.zig");
const reset = @import("../reset.zig");

const status_base = regs.status_base;
const status_span = regs.status_span;
const control_base = regs.control_base;
pub const control_span = regs.control_span;
const filter_base = regs.filter_base;
const filter_span = regs.filter_span;

/// Default VCC rail presented to every comparator (3.3 V on EK-RA8D2).
const rail_millivolts: u16 = 3300;
/// Maximum comparator stabilization delay td(E-A) from PVDE=1 to CMPE=1 (HUM Table 69.118).
const stabilize_ns: u64 = 20_000;

pub const field_lock = @import("field_lock.zig");

/// The register fields and the Vdet table, in src/chip/periph/lvd/regs.zig.
pub const regs = @import("regs.zig");

pub const compare = regs.compare;
pub const control = regs.control;
pub const irq = regs.irq;
pub const status = regs.status;
pub const hysteresis = regs.hysteresis;
pub const lock = regs.lock;
pub const Edge = regs.Edge;
const level_min = regs.level_min;
const level_max = regs.level_max;
pub const detectVoltage = regs.detectVoltage;
pub const interlock = @import("interlock.zig");

pub const Series = regs.Series;

/// Pending maskable ICU/ELC events from PVD1 and PVD2.
pub const Due = Bounded(u16, 2);

pub const Channel = @import("channel.zig").Channel;

/// PVD1, PVD2, PVD4, PVD5 in that order; channels 0 and 3 are not on this part
/// (HUM Ch 8.1 Table 8.1 p 300).
const series_of = [4]Series{ .monitor, .monitor, .reset_only, .reset_only };
const reset_sources = [4]reset.Source{ .lvd1, .lvd2, .lvd4, .lvd5 };

pub const Lvd = struct {
    channels: [4]Channel,
    rail_mv: u16 = rail_millivolts,
    now_ns: u64 = 0,
    /// PVDLR.LOCK resets to 1, so the n channels are locked out of reset.
    locked: bool = true,
    unlock_spent: bool = false,
    dropped: u32 = 0,
    /// FSAMP stores refused for the filter state they were made in.
    fields: field_lock.Locked = .{},
    /// RHSEL/RN stores refused for the combination they would have made.
    bands: interlock.Locked = .{},

    pub fn init() Lvd {
        var unit = Lvd{ .channels = undefined };
        for (&unit.channels, series_of) |*channel, series| {
            channel.* = .{ .series = series };
        }
        return unit;
    }

    pub fn quiet(self: *const Lvd) bool {
        for (&self.channels) |*channel| {
            if (!channel.quiet()) return false;
        }
        return self.dropped == 0 and self.fields.quiet() and self.bands.quiet();
    }

    /// Update the board supply rail (mV) and re-evaluate all four PVD channels.
    pub fn setRail(self: *Lvd, millivolts: u16) void {
        self.rail_mv = millivolts;
        for (&self.channels) |*channel| {
            channel.evaluate(self.rail_mv);
        }
    }

    /// Drain maskable ICU/ELC events from PVD1 and PVD2 (`RI=0, IRQSEL=1`).
    pub fn dueEvents(self: *Lvd) Due {
        var due = Due{};
        if (self.channels[0].irq_pending) {
            self.channels[0].irq_pending = false;
            due.appendAssumeCapacity(regs.event.pvd1);
        }
        if (self.channels[1].irq_pending) {
            self.channels[1].irq_pending = false;
            due.appendAssumeCapacity(regs.event.pvd2);
        }
        return due;
    }

    /// Drain NMI mask (`icu.nmi.bit.pvd1 | pvd2`) from PVD1/PVD2 (`RI=0, IRQSEL=0`).
    pub fn takeNmiMask(self: *Lvd) u32 {
        var mask: u32 = 0;
        if (self.channels[0].nmi_pending) {
            self.channels[0].nmi_pending = false;
            mask |= nmi.bit.pvd1;
        }
        if (self.channels[1].nmi_pending) {
            self.channels[1].nmi_pending = false;
            mask |= nmi.bit.pvd2;
        }
        return mask;
    }

    /// Consume the first pending reset request across PVD1/2/4/5.
    pub fn takeReset(self: *Lvd) ?reset.Source {
        return self.takeResetMasked(false, false);
    }

    /// Consume the first unmasked pending reset request (honoring SYRSTMSK2).
    pub fn takeResetMasked(self: *Lvd, mask_pvd1: bool, mask_pvd2: bool) ?reset.Source {
        for (&self.channels, 0..) |*channel, i| {
            if (!channel.reset_requested) continue;
            channel.reset_requested = false;
            if (i == 0 and mask_pvd1) continue;
            if (i == 1 and mask_pvd2) continue;
            return reset_sources[i];
        }
        return null;
    }

    pub fn advanceTo(self: *Lvd, now_ns: u64) void {
        const delta = now_ns -| self.now_ns;
        if (now_ns > self.now_ns) self.now_ns = now_ns;
        self.tickFor(delta);
    }

    pub fn tickFor(self: *Lvd, elapsed_ns: u64) void {
        if (elapsed_ns == 0) return;
        for (&self.channels) |*channel| {
            if (channel.stabilize_rem_ns == 0) continue;
            channel.stabilize_rem_ns -|= elapsed_ns;
            if (channel.stabilize_rem_ns == 0) channel.evaluate(self.rail_mv);
        }
    }

    pub fn read(self: *Lvd, address: u32, width: u3) u32 {
        var value: u32 = 0;
        var i: u3 = 0;
        while (i < width) : (i += 1) {
            const shift: u5 = @as(u5, i) * 8;
            value |= @as(u32, self.readByte(address +% i)) << shift;
        }
        return value;
    }

    pub fn write(self: *Lvd, address: u32, width: u3, value: u32) void {
        var i: u3 = 0;
        while (i < width) : (i += 1) {
            const shift: u5 = @as(u5, i) * 8;
            self.writeByte(address +% i, @truncate(value >> shift));
        }
    }

    fn readByte(self: *Lvd, address: u32) u8 {
        const slot = decode(address) orelse return 0;
        const channel = &self.channels[slot.index];
        return switch (slot.kind) {
            .cr1 => channel.cr1,
            .sr => channel.readStatus(),
            .cmpcr => channel.cmpcr,
            .cr0 => channel.readControl(),
            .fcr => channel.fcr,
            .pvdlr => if (self.locked) lock.bit else 0,
        };
    }

    fn writeByte(self: *Lvd, address: u32, value: u8) void {
        const slot = decode(address) orelse return;
        if (slot.kind == .pvdlr) return self.writeLock(value);
        const channel = &self.channels[slot.index];
        if (channel.series == .reset_only and self.locked) {
            self.dropped +%= 1;
            channel.touched = true;
            return;
        }
        channel.touched = true;
        switch (slot.kind) {
            .cr1 => channel.cr1 = value & irq.writable,
            .sr => channel.writeStatus(value),
            .cmpcr => self.writeCompare(channel, value),
            .cr0 => self.writeControl(channel, value),
            .fcr => channel.fcr = self.bands.band(channel.series, channel.cr0, value),
            .pvdlr => unreachable,
        }
    }

    fn writeCompare(self: *Lvd, channel: *Channel, value: u8) void {
        switch (self.fields.compare(channel.cmpcr, value)) {
            .prohibited_level => {
                channel.reserved_level +%= 1;
                return;
            },
            .locked_compare => return,
            .accepted => {},
        }
        const was_en = channel.cmpcr & compare.enable != 0;
        channel.cmpcr = value & (compare.level | compare.enable);
        const now_en = channel.cmpcr & compare.enable != 0;
        if (!was_en and now_en) {
            channel.stabilize_rem_ns = stabilize_ns;
            if (channel.cr0 & control.cmpe != 0) channel.latchPremature();
        } else if (was_en and !now_en) {
            channel.stabilize_rem_ns = 0;
        }
        channel.evaluate(self.rail_mv);
    }

    fn writeControl(self: *Lvd, channel: *Channel, value: u8) void {
        const was_cmpe = channel.cr0 & control.cmpe != 0;
        const kept = self.fields.filter(channel.cr0, value);
        channel.cr0 = self.bands.negate(channel.series, channel.fcr, channel.cr0, kept);
        const now_cmpe = channel.cr0 & control.cmpe != 0;
        if (!was_cmpe and now_cmpe and (channel.cmpcr & compare.enable != 0) and channel.stabilize_rem_ns > 0) {
            channel.latchPremature();
        }
        channel.evaluate(self.rail_mv);
    }

    fn writeLock(self: *Lvd, value: u8) void {
        if (self.unlock_spent) {
            self.locked = true;
            return;
        }
        if (value & lock.bit == 0) {
            self.locked = false;
            self.unlock_spent = true;
            return;
        }
        self.locked = true;
    }

    fn window(self: *Lvd, name: []const u8, base: u32, span: u32) periph.Block {
        return .{
            .name = name,
            .base = base,
            .size = span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    pub fn statusBlock(self: *Lvd) periph.Block {
        return self.window("SYSC-PVD-SR", status_base, status_span);
    }

    pub fn controlBlock(self: *Lvd) periph.Block {
        return self.window("SYSC-PVD-CR", control_base, control_span);
    }

    pub fn filterBlock(self: *Lvd) periph.Block {
        return self.window("SYSC-PVD-FCR", filter_base, filter_span);
    }
};

pub const Register = regs.Register;
pub const at = regs.at;
const pvdlr_at = regs.pvdlr_at;
const decode = regs.decode;

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Lvd = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Lvd = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The channel names the end-of-run report uses, in `series_of` order.
pub const names = [4][]const u8{ "PVD1", "PVD2", "PVD4", "PVD5" };

const lvd = @This();

const pvd1: u2 = 0;

const pvd2: u2 = 1;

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

test "PVD1/2 route maskable IRQ when IRQSEL=1, NMI when IRQSEL=0, and reset when RI=1" {
    var unit = lvd.Lvd.init();
    // PVD1: fall, maskable IRQ (IRQSEL=1, RI=0, RIE=1).
    armChannel(&unit, pvd1, .fall, lvl_healthy);
    unit.write(lvd.at(pvd1, .cr1), 1, @backingInt(lvd.Edge.fall) | lvd.irq.irqsel);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe | lvd.control.rie);

    // PVD2: fall, NMI (IRQSEL=0, RI=0, RIE=1).
    armChannel(&unit, pvd2, .fall, lvl_healthy);
    unit.write(lvd.at(pvd2, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe | lvd.control.rie);

    unit.setRail(2500);
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(lvd.regs.event.pvd1, due.constSlice()[0]);
    try std.testing.expectEqual(nmi.bit.pvd2, unit.takeNmiMask());
    try std.testing.expectEqual(@as(u32, 0), unit.takeNmiMask());
    try std.testing.expectEqual(@as(?reset.Source, null), unit.takeReset());

    // Recover rail, switch PVD1 to reset mode (RI=1, RIE=1), then dip again -> .lvd1 reset.
    unit.setRail(3300);
    unit.write(lvd.at(pvd1, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe | lvd.control.rie | lvd.control.ri);
    unit.setRail(2500);
    try std.testing.expectEqual(@as(?reset.Source, .lvd1), unit.takeReset());
    try std.testing.expectEqual(@as(?reset.Source, null), unit.takeReset());
}

test "PVD4 reset-only channel triggers lvd4 reset on rail dip when RE=1" {
    var unit = lvd.Lvd.init();
    unit.write(lvd.pvdlr_at, 1, 0);
    armChannel(&unit, pvd4, .both, lvl_healthy);
    unit.write(lvd.at(pvd4, .cr0), 1, lvd.control.dfdis | lvd.control.cmpe | lvd.control.rie);
    unit.setRail(2500);
    try std.testing.expectEqual(@as(?reset.Source, .lvd4), unit.takeReset());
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

test {
    _ = field_lock;
    _ = interlock;
    _ = regs;
}
