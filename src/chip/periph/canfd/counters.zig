//! CAN-FD error counters (TEC/REC) and error-state machine (HUM Ch 41).
//!
//! Tracks Transmit Error Counter (CFDCnSTS[31:24]), Receive Error Counter
//! (CFDCnSTS[23:16]), Error Passive (EPST, >= 128), and Bus-Off (BOSTS,
//! TEC >= 255), returning the matching CFDCnERFL flags on each transition.
const std = @import("std");

const error_flags = @import("error_flags.zig");
const regs = @import("regs.zig");

pub const warning_threshold: u8 = 96;
pub const passive_threshold: u8 = 128;
pub const bus_off_threshold: u8 = 255;

pub const Counters = struct {
    tec: u8 = 0,
    rec: u8 = 0,
    bus_off: bool = false,
    tx_errors: u32 = 0,
    rx_errors: u32 = 0,
    bus_off_entries: u32 = 0,

    pub fn quiet(self: *const Counters) bool {
        return self.tec == 0 and self.rec == 0 and !self.bus_off and
            self.tx_errors == 0 and self.rx_errors == 0 and self.bus_off_entries == 0;
    }

    pub fn errorWarning(self: *const Counters) bool {
        return self.tec >= warning_threshold or self.rec >= warning_threshold;
    }

    pub fn errorPassive(self: *const Counters) bool {
        return self.tec >= passive_threshold or self.rec >= passive_threshold;
    }

    pub fn cnstsBits(self: *const Counters) u32 {
        var bits: u32 = (@as(u32, self.tec) << regs.field.tec_shift) |
            (@as(u32, self.rec) << regs.field.rec_shift);
        if (self.errorPassive()) bits |= regs.field.epst;
        if (self.bus_off) bits |= regs.field.bosts;
        return bits;
    }

    /// Record a transmit error (ISO 11898-1 default delta = 8) and return ERFL bits.
    pub fn recordTxError(self: *Counters, delta: u8) u32 {
        self.tx_errors +%= 1;
        const was_warn = self.errorWarning();
        const was_passive = self.errorPassive();
        const was_bo = self.bus_off;
        self.tec +|= delta;
        if (self.tec >= bus_off_threshold) self.bus_off = true;
        var flags: u32 = error_flags.bit.bef;
        if (!was_warn and self.errorWarning()) flags |= error_flags.bit.ewf;
        if (!was_passive and self.errorPassive()) flags |= error_flags.bit.epf;
        if (!was_bo and self.bus_off) {
            self.bus_off_entries +%= 1;
            flags |= error_flags.bit.boef;
        }
        return flags;
    }

    /// Record a receive error (ISO 11898-1 default delta = 1) and return ERFL bits.
    pub fn recordRxError(self: *Counters, delta: u8) u32 {
        self.rx_errors +%= 1;
        const was_warn = self.errorWarning();
        const was_passive = self.errorPassive();
        self.rec +|= delta;
        var flags: u32 = error_flags.bit.bef;
        if (!was_warn and self.errorWarning()) flags |= error_flags.bit.ewf;
        if (!was_passive and self.errorPassive()) flags |= error_flags.bit.epf;
        return flags;
    }

    pub fn recordTxSuccess(self: *Counters) void {
        if (self.tec > 0 and !self.bus_off) self.tec -= 1;
    }

    pub fn recordRxSuccess(self: *Counters) void {
        if (self.rec > 0) self.rec -= 1;
    }

    /// Leave bus-off (reset mode or recovery), returning ERFL.BORF if recovering.
    pub fn recoverBusOff(self: *Counters) u32 {
        if (!self.bus_off) return 0;
        self.bus_off = false;
        self.tec = 0;
        return error_flags.bit.borf;
    }
};

test "TEC increments through warning, passive, bus-off, and recovery" {
    var c: Counters = .{};
    try std.testing.expect(c.quiet());
    var flags = c.recordTxError(96);
    try std.testing.expect(flags & error_flags.bit.ewf != 0);
    try std.testing.expectEqual(@as(u32, 0), flags & error_flags.bit.epf);

    flags = c.recordTxError(32);
    try std.testing.expect(flags & error_flags.bit.epf != 0);
    try std.testing.expect(c.cnstsBits() & regs.field.epst != 0);

    flags = c.recordTxError(128);
    try std.testing.expect(flags & error_flags.bit.boef != 0);
    try std.testing.expect(c.bus_off);
    try std.testing.expect(c.cnstsBits() & regs.field.bosts != 0);
    try std.testing.expectEqual(@as(u8, 255), @as(u8, @truncate(c.cnstsBits() >> regs.field.tec_shift)));

    const rec_flags = c.recoverBusOff();
    try std.testing.expectEqual(error_flags.bit.borf, rec_flags);
    try std.testing.expect(!c.bus_off);
    try std.testing.expectEqual(@as(u8, 0), c.tec);
}

test "REC increments and successes decay counters" {
    var c: Counters = .{};
    _ = c.recordRxError(100);
    try std.testing.expectEqual(@as(u8, 100), @as(u8, @truncate(c.cnstsBits() >> regs.field.rec_shift)));
    c.recordRxSuccess();
    try std.testing.expectEqual(@as(u8, 99), c.rec);
    _ = c.recordTxError(10);
    c.recordTxSuccess();
    try std.testing.expectEqual(@as(u8, 9), c.tec);
}
