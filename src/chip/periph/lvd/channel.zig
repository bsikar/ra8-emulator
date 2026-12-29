//! Per-channel PVD voltage comparator state and crossing logic (HUM Ch 8).
const regs = @import("regs.zig");

const compare = regs.compare;
const control = regs.control;
const detectVoltage = regs.detectVoltage;
const Edge = regs.Edge;
const hysteresis = regs.hysteresis;
const irq = regs.irq;
const Series = regs.Series;
const status = regs.status;

/// One voltage monitor: its four register shadows and comparator state.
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
    reset_requested: bool = false,
    irq_pending: bool = false,
    nmi_pending: bool = false,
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

    pub fn latchPremature(self: *Channel) void {
        self.premature_cmpe +%= 1;
        if (self.series == .monitor) self.det = true;
    }

    fn inResetBand(self: *const Channel) bool {
        const rise_band = (self.fcr & hysteresis.rhsel) != 0;
        return if (rise_band) self.above else !self.above;
    }

    pub fn evaluate(self: *Channel, rail_mv: u16) void {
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
        self.handleCrossing();
    }

    fn handleCrossing(self: *Channel) void {
        if (self.series == .reset_only) {
            if ((self.cr0 & control.rie) != 0 and self.inResetBand()) {
                self.reset_requested = true;
            }
            return;
        }
        if ((self.cr0 & control.ri) != 0) {
            if (!self.inResetBand()) return;
            self.det = true;
            if ((self.cr0 & control.rie) != 0) self.reset_requested = true;
            return;
        }
        const wanted = switch (self.edge()) {
            .rise => self.above,
            .fall => !self.above,
            .both => true,
            .prohibited => false,
        };
        if (!wanted) return;
        self.det = true;
        if ((self.cr0 & control.rie) == 0) return;
        if ((self.cr1 & irq.irqsel) != 0) {
            self.irq_pending = true;
        } else {
            self.nmi_pending = true;
        }
    }

    pub fn readStatus(self: *const Channel) u8 {
        var value: u8 = 0;
        if (self.det) value |= status.det;
        if (self.live and self.above) value |= status.mon;
        return value;
    }

    pub fn writeStatus(self: *Channel, value: u8) void {
        if (!self.det) return;
        if (value & status.det == 0) {
            self.det = false;
        } else {
            self.refused_clears +%= 1;
        }
    }

    pub fn readControl(self: *const Channel) u8 {
        const marker: u8 = if (self.series == .monitor) control.m_marker else control.n_marker;
        return self.cr0 | marker;
    }

    pub fn quiet(self: *const Channel) bool {
        return !self.touched;
    }
};
