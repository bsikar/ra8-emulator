//! PVD: the programmable voltage monitors, so a rail check reports the rail.
//!
//! The RA8D2 carries four voltage-detection channels inside the SYSC window
//! (HUM Ch 8 "Programmable Voltage Detection", p 300-316). PVD1 and PVD2 are
//! the "m" series, with a status register and an interrupt path; PVD4 and PVD5
//! are the "n" series, reset-only, with no status register at all. The
//! registers are scattered across three stretches of SYSC rather than sitting
//! in one window, so this block claims three ranges and answers for all of
//! them (ra8_lvd_regs.h, offsets verified there against FSP R_SYSTEM_Type).
//!
//!   0x4001_E0E0 +4    PVD1CR1, PVD1SR, PVD2CR1, PVD2SR
//!   0x4001_EA58 +0x2C PVDmCMPCR and PVDmCR0 for all four channels
//!   0x4001_EB20 +0x18 PVDmFCR for all four, then PVDLR
//!
//! THE RESET BAND AND ITS NEGATION INTERLOCK. RHSEL = 1 needs PVDmCR0.RI
//! already set, and RN = 1 is prohibited while RHSEL = 1 (HUM Ch 8.2.8
//! p 308, Ch 8.2.4 p 305). Both rules, why only m channels are gated and
//! why a standing bit is left alone, live in src/chip/periph/lvd/interlock.zig.
//!
//! FIELD-WRITE GATES AND STABILIZATION. FSAMP requires DFDIS=1; PVDLVL rejects
//! prohibited encodings and simultaneous PVDLVL+PVDE writes (HUM Ch 8.2.2 p 303);
//! CMPE=1 before td(E-A) (20 us, Table 69.118) latches startup DET on m channels.

const periph = @import("../registry.zig");

pub const status_base = regs.status_base;
pub const status_span = regs.status_span;
pub const control_base = regs.control_base;
pub const control_span = regs.control_span;
pub const filter_base = regs.filter_base;
pub const filter_span = regs.filter_span;

/// The supply the board model presents to every comparator. The EK-RA8D2 runs
/// VCC at 3.3 V; there is no analog rail to sample in an instruction-stepped
/// emulator, so this is the one number the whole block is measured against.
pub const rail_millivolts: u16 = 3300;
/// Maximum comparator stabilization delay td(E-A) from PVDE=1 to CMPE=1 (HUM Table 69.118).
pub const stabilize_ns: u64 = 20_000;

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
pub const level_min = regs.level_min;
pub const level_max = regs.level_max;
pub const detect_millivolts = regs.detect_millivolts;
pub const detectVoltage = regs.detectVoltage;
pub const interlock = @import("interlock.zig");

pub const Series = regs.Series;

/// One voltage monitor: its four register shadows and the comparator state
/// they add up to. An n-series channel has no CR1 and no SR, so `det` and
/// `above` stay untouched there.
pub const Channel = struct {
    series: Series,
    cmpcr: u8 = compare.reset,
    cr0: u8 = 0,
    cr1: u8 = 0,
    fcr: u8 = 0,
    det: bool = false,
    above: bool = false,
    live: bool = false,
    stabilize_rem_ns: u64 = 0,
    crossings: u32 = 0,
    reserved_level: u32 = 0,
    refused_clears: u32 = 0,
    premature_cmpe: u32 = 0,
    touched: bool = false,

    pub fn edge(self: *const Channel) Edge {
        return @fromBackingInt(@intCast(@as(u2, @truncate(self.cr1 & irq.idtsel))));
    }

    /// Whether a DET latch would reach the CPU: RIE armed on an m channel.
    pub fn armed(self: *const Channel) bool {
        return self.series == .monitor and self.cr0 & control.rie != 0;
    }

    /// Re-evaluate the comparator after a write that could have moved it, and
    /// latch DET when the result crossed in the direction IDTSEL asked for.
    ///
    /// Enabling the detector establishes a baseline rather than counting as a
    /// crossing: the comparator output becomes valid, it does not transition.
    /// Only a later change of the result is a crossing.
    fn latchPremature(self: *Channel) void {
        self.premature_cmpe +%= 1;
        if (self.series == .monitor) self.det = true;
    }

    fn evaluate(self: *Channel, rail_mv: u16) void {
        const was_live = self.live;
        const was_above = self.above;
        const ready = (self.cmpcr & compare.enable != 0) and
            (self.cr0 & control.cmpe != 0) and
            (self.stabilize_rem_ns == 0);
        if (!ready) {
            self.live = false;
            return;
        }
        const threshold = detectVoltage(self.cmpcr) orelse {
            self.live = false;
            return;
        };
        self.live = true;
        self.above = rail_mv >= threshold;
        if (!was_live or self.above == was_above) return;
        self.crossings +%= 1;
        const wanted = switch (self.edge()) {
            .rise => self.above,
            .fall => !self.above,
            .both => true,
            .prohibited => false,
        };
        if (wanted and self.series == .monitor) self.det = true;
    }

    fn readStatus(self: *const Channel) u8 {
        var value: u8 = 0;
        if (self.det) value |= status.det;
        if (self.live and self.above) value |= status.mon;
        return value;
    }

    /// PVDmSR.DET is write-0-to-clear (HUM Ch 8.2.7 p 307). A driver that
    /// "acknowledges" it by writing a 1, the way a W1C flag elsewhere on this
    /// part would want, clears nothing and is counted instead of ignored.
    fn writeStatus(self: *Channel, value: u8) void {
        if (!self.det) return;
        if (value & status.det == 0) {
            self.det = false;
        } else {
            self.refused_clears +%= 1;
        }
    }

    fn readControl(self: *const Channel) u8 {
        const marker: u8 = if (self.series == .monitor) control.m_marker else control.n_marker;
        return self.cr0 | marker;
    }

    pub fn quiet(self: *const Channel) bool {
        return !self.touched;
    }
};

/// PVD1, PVD2, PVD4, PVD5 in that order; channels 0 and 3 are not on this part
/// (HUM Ch 8.1 Table 8.1 p 300).
pub const series_of = [4]Series{ .monitor, .monitor, .reset_only, .reset_only };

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

    pub fn setRail(self: *Lvd, millivolts: u16) void {
        self.rail_mv = millivolts;
        for (&self.channels) |*channel| {
            channel.evaluate(self.rail_mv);
        }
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
        // The lock covers the n channels' control registers only; PVD1 and
        // PVD2 are never gated by it (HUM Ch 8.2.10 p 309).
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

    /// PVDLR takes exactly one 0 after reset to release the n channels, and
    /// any write after that re-locks them until the next power-on reset.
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

pub const cmpcr_offsets = regs.cmpcr_offsets;
pub const cr0_offsets = regs.cr0_offsets;
pub const fcr_offsets = regs.fcr_offsets;
pub const Register = regs.Register;
pub const at = regs.at;
pub const pvdlr_at = regs.pvdlr_at;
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
