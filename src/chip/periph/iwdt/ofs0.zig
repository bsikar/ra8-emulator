//! The IWDT's view of OFS0: start mode, timeout, divider, window, expiry action,
//! and low-power stop control (HUM Ch 7.2.1 & Ch 28).
//!
//! On the RA8D2/RA8P1/RA8E1 the IWDT auto-starts from OFS0[14:1]:
//!   b1      IWDTSTRT     0 = auto-start at reset, 1 = stopped
//!   b3:2    IWDTTOPS     timeout cycles: 128, 512, 1024, 2048
//!   b7:4    IWDTCKS      ~15 kHz IWDTCLK divider: /1, /16, /32, /64, /128, /256
//!   b9:8    IWDTRPES     window end: 75%, 50%, 25%, 0%
//!   b11:10  IWDTRPSS     window start: 25%, 50%, 75%, 100%
//!   b12     IWDTRSTIRQS  0 = NMI/IRQ, 1 = reset
//!   b14     IWDTSTPCTL   0 = keep counting in low-power modes, 1 = stop (SLCSTP)
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Where the word sits in MRAM (ra8_hal/ofs.zig, ra8_ofs0_addr).
pub const address: u32 = 0x02C9_F040;

/// What a part that was never programmed reads back.
pub const erased: u32 = 0xFFFF_FFFF;

/// Dedicated IWDT oscillator frequency (~15 kHz, HUM Ch 28.1).
pub const iwdtclk_hz: u64 = 15_000;

/// OFS0 bit positions and masks for the IWDT half (bits [14:1]).
pub const field = struct {
    /// IWDTSTRT (b1): 0 = auto-start at reset, 1 = stopped.
    pub const strt: u32 = 0x0000_0002;
    pub const tops_shift: u5 = 2;
    pub const tops: u32 = 0x0000_000C;
    pub const cks_shift: u5 = 4;
    pub const cks: u32 = 0x0000_00F0;
    pub const rpes_shift: u5 = 8;
    pub const rpes: u32 = 0x0000_0300;
    pub const rpss_shift: u5 = 10;
    pub const rpss: u32 = 0x0000_0C00;
    /// IWDTRSTIRQS (b12): 0 = NMI, 1 = reset.
    pub const rstirqs: u32 = 0x0000_1000;
    /// IWDTSTPCTL (b14): 0 = continue in Sleep/Standby, 1 = stop.
    pub const stpctl: u32 = 0x0000_4000;
};

/// IWDTTOPS[1:0]: timeout cycle counts (HUM Table 28.2).
const tops_cycles = [4]u16{ 128, 512, 1024, 2048 };

/// IWDTRPSS[1:0]: window start as a percentage of the timeout period.
const window_start_percent = [4]u8{ 25, 50, 75, 100 };

/// IWDTRPES[1:0]: window end as a percentage of the timeout period.
const window_end_percent = [4]u8{ 75, 50, 25, 0 };

/// Inclusive counter bounds where a refresh is permitted.
pub const WindowBounds = struct {
    opens: u16,
    closes: u16,
};

/// Decoded IWDT configuration from OFS0[14:1].
pub const Decoded = struct {
    auto_start: bool,
    tops: u2,
    cks: u4,
    rpes: u2,
    rpss: u2,
    reset_on_expiry: bool,
    stop_in_low_power: bool,

    pub fn timeoutCycles(self: Decoded) u16 {
        return ofs0TimeoutCycles(self.tops);
    }

    pub fn reload(self: Decoded) u16 {
        return self.timeoutCycles() - 1;
    }

    pub fn divider(self: Decoded) u32 {
        return ofs0Divider(self.cks);
    }

    pub fn nsPerCount(self: Decoded) u64 {
        return ofs0NsPerCount(self.cks);
    }

    pub fn window(self: Decoded) WindowBounds {
        return windowBounds(self.tops, self.rpss, self.rpes);
    }

    /// Equivalent IWDTCR halfword encoding.
    pub fn iwdtcr(self: Decoded) u16 {
        return @as(u16, self.tops) |
            (@as(u16, self.cks) << 4) |
            (@as(u16, self.rpes) << 8) |
            (@as(u16, self.rpss) << 12);
    }

    /// Equivalent IWDTRCR byte (bit 7 = RSTIRQS).
    pub fn iwdtrcr(self: Decoded) u8 {
        return if (self.reset_on_expiry) 0x80 else 0x00;
    }

    /// Equivalent IWDTCSTPR byte (bit 7 = SLCSTP).
    pub fn iwdtcstpr(self: Decoded) u8 {
        return if (self.stop_in_low_power) 0x80 else 0x00;
    }
};

/// Whether this option word starts the IWDT at reset.
pub fn autoStarts(word: u32) bool {
    return word & field.strt == 0;
}

/// Decode all IWDT configuration fields from `OFS0`.
pub fn decode(word: u32) Decoded {
    return .{
        .auto_start = autoStarts(word),
        .tops = @truncate((word & field.tops) >> field.tops_shift),
        .cks = @truncate((word & field.cks) >> field.cks_shift),
        .rpes = @truncate((word & field.rpes) >> field.rpes_shift),
        .rpss = @truncate((word & field.rpss) >> field.rpss_shift),
        .reset_on_expiry = (word & field.rstirqs) != 0,
        .stop_in_low_power = (word & field.stpctl) != 0,
    };
}

/// Timeout cycle count for `IWDTTOPS[1:0]`.
pub fn timeoutCycles(tops: u2) u16 {
    return ofs0TimeoutCycles(tops);
}

fn ofs0TimeoutCycles(tops: u2) u16 {
    return tops_cycles[tops];
}

/// Clock divider for `IWDTCKS[3:0]` (HUM Table 28.2). Prohibited codes fall back
/// to /128, the erased-flash `0xF` default.
pub fn divider(cks: u4) u32 {
    return ofs0Divider(cks);
}

fn ofs0Divider(cks: u4) u32 {
    return switch (cks) {
        0x0 => 1,
        0x2 => 16,
        0x3 => 32,
        0x4 => 64,
        0xF => 128,
        0x5 => 256,
        else => 128,
    };
}

/// Virtual nanoseconds per single IWDT down-counter decrement at ~15 kHz IWDTCLK.
pub fn nsPerCount(cks: u4) u64 {
    return ofs0NsPerCount(cks);
}

fn ofs0NsPerCount(cks: u4) u64 {
    return (@as(u64, ofs0Divider(cks)) * std.time.ns_per_s) / iwdtclk_hz;
}

/// Inclusive refresh window counter bounds for `tops`, `rpss`, and `rpes`.
pub fn windowBounds(tops: u2, rpss: u2, rpes: u2) WindowBounds {
    const full = ofs0TimeoutCycles(tops);
    return .{
        .opens = percentOf(full, window_start_percent[rpss]),
        .closes = percentOf(full, window_end_percent[rpes]),
    };
}

fn percentOf(full: u16, percent: u8) u16 {
    return @intCast((@as(u32, full) * percent) / 100);
}

const ofs0 = chip_root.periph.iwdt.ofs0;

test "an erased option word leaves the IWDT stopped with default fields" {
    try std.testing.expect(!ofs0.autoStarts(ofs0.erased));
    const d = ofs0.decode(ofs0.erased);
    try std.testing.expect(!d.auto_start);
    try std.testing.expectEqual(@as(u16, 2048), d.timeoutCycles());
    try std.testing.expectEqual(@as(u16, 2047), d.reload());
    try std.testing.expectEqual(@as(u32, 128), d.divider());
    try std.testing.expectEqual(@as(u16, 2048), d.window().opens);
    try std.testing.expectEqual(@as(u16, 0), d.window().closes);
    try std.testing.expect(d.reset_on_expiry);
    try std.testing.expect(d.stop_in_low_power);
}

test "IWDTSTRT clear selects auto-start" {
    try std.testing.expect(ofs0.autoStarts(ofs0.erased & ~ofs0.field.strt));
}

test "only the start bit decides autoStarts" {
    try std.testing.expect(ofs0.autoStarts(0x0000_0000));
    try std.testing.expect(!ofs0.autoStarts(ofs0.field.strt));
}

test "decode extracts TOPS, CKS, RPES, RPSS, RSTIRQS, and STPCTL from OFS0[14:1]" {
    // STRT=0, TOPS=2 (1024), CKS=3 (/32), RPES=2 (25%), RPSS=2 (75%), RSTIRQS=0 (NMI), STPCTL=0.
    const word: u32 = (2 << ofs0.field.tops_shift) |
        (3 << ofs0.field.cks_shift) |
        (2 << ofs0.field.rpes_shift) |
        (2 << ofs0.field.rpss_shift);
    const d = ofs0.decode(word);
    try std.testing.expect(d.auto_start);
    try std.testing.expectEqual(@as(u16, 1024), d.timeoutCycles());
    try std.testing.expectEqual(@as(u16, 1023), d.reload());
    try std.testing.expectEqual(@as(u32, 32), d.divider());
    try std.testing.expectEqual(@as(u16, 768), d.window().opens);
    try std.testing.expectEqual(@as(u16, 256), d.window().closes);
    try std.testing.expect(!d.reset_on_expiry);
    try std.testing.expect(!d.stop_in_low_power);
    try std.testing.expectEqual(@as(u16, 0x2232), d.iwdtcr());
    try std.testing.expectEqual(@as(u8, 0x00), d.iwdtrcr());
    try std.testing.expectEqual(@as(u8, 0x00), d.iwdtcstpr());
}

test "IWDTCKS decodes all six legal dividers and maps prohibited codes to /128" {
    const pairs = [_][2]u32{
        .{ 0x0, 1 },
        .{ 0x2, 16 },
        .{ 0x3, 32 },
        .{ 0x4, 64 },
        .{ 0xF, 128 },
        .{ 0x5, 256 },
        .{ 0x1, 128 },
        .{ 0xA, 128 },
    };
    for (pairs) |pair| {
        try std.testing.expectEqual(pair[1], ofs0.divider(@intCast(pair[0])));
    }
    try std.testing.expectEqual(@as(u64, 66_666), ofs0.nsPerCount(0x0));
    try std.testing.expectEqual(@as(u64, 8_533_333), ofs0.nsPerCount(0xF));
}
