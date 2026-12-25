//! Shared PLLmCCR / PLLmCCR2 register pair, write counters, and CCR2 rule.
//!
//! Both PLLs use the same field layout (11-bit quarter-multiplier mask 0x7FF).
//! Output divider code `0000` in PLODIVP/Q/R is prohibited (HUM Ch 9.2.7/10/12);
//! any CCR2 write containing `0000` is dropped atomically. Stop-barrier checks
//! against OSCSF are performed by the caller (`pll.zig`).
const div = @import("div.zig");
const lanes = @import("../lanes.zig");

/// One PLL's two configuration words and what the run did to them.
pub const Config = struct {
    /// PLLmCCR: input divider, source select and the packed multiplier.
    ccr: u32 = 0,
    /// PLLmCCR2: the three output divider codes.
    ccr2: u16 = 0,
    /// Stores that landed.
    stores: u32 = 0,
    /// Stores dropped because the PLL was still running.
    dropped_running: u32 = 0,
    /// CCR2 stores rejected whole for carrying a prohibited divider code.
    prohibited_divider: u32 = 0,

    pub fn quiet(self: Config) bool {
        return self.stores == 0 and self.dropped_running == 0 and
            self.prohibited_divider == 0;
    }

    /// Whether firmware has configured this PLL at all, which is what decides
    /// if the report has anything to say about it.
    pub fn configured(self: Config) bool {
        return self.ccr != 0 or self.ccr2 != 0;
    }

    pub fn source(self: Config) div.Source {
        return div.sourceOf(self.ccr);
    }

    pub fn multiplier(self: Config) div.Multiplier {
        return div.multiplierOf(self.ccr);
    }

    /// The input divider ratio, or null when PLIDIV carries the code the part
    /// does not define.
    pub fn inputRatio(self: Config) ?u8 {
        return div.inputRatio(div.inputCodeOf(self.ccr));
    }

    /// P, Q and R output ratios. A null entry is a field never written, which
    /// a landed store cannot leave behind.
    pub fn outputRatios(self: Config) [3]?u8 {
        const codes = div.outputCodesOf(self.ccr2);
        return .{
            div.outputRatio(codes[0]),
            div.outputRatio(codes[1]),
            div.outputRatio(codes[2]),
        };
    }

    /// A store the PLL's own barrier turned away.
    pub fn refuseRunning(self: *Config) void {
        self.dropped_running +%= 1;
    }

    pub fn storeCcr(self: *Config, at: u32, width: u3, value: u32) void {
        self.ccr = lanes.merge(self.ccr, at, width, value);
        self.stores +%= 1;
    }

    /// CCR2 takes the whole word or none of it: one prohibited field and
    /// silicon drops the write and keeps what was there. Judged on the MERGED
    /// word, because that is the value the register would take.
    pub fn storeCcr2(self: *Config, at: u32, width: u3, value: u32) void {
        const written: u16 = @truncate(lanes.merge(self.ccr2, at, width, value));
        if (!div.outputsAllowed(written)) {
            self.prohibited_divider +%= 1;
            return;
        }
        self.ccr2 = written;
        self.stores +%= 1;
    }
};

test "pll config reset state is quiet, unconfigured, and returns null output ratios" {
    const cfg: Config = .{};
    try std.testing.expect(cfg.quiet());
    try std.testing.expect(!cfg.configured());
    try std.testing.expectEqual(div.Source.main, cfg.source());
    try std.testing.expectEqual(@as(?u8, 1), cfg.inputRatio());
    try std.testing.expectEqual([3]?u8{ null, null, null }, cfg.outputRatios());
}

test "pll config storeCcr merges lanes and tracks undefined input divider" {
    var cfg: Config = .{};
    cfg.storeCcr(0, 4, 0x0000_FA02);
    try std.testing.expect(!cfg.quiet());
    try std.testing.expect(cfg.configured());
    try std.testing.expectEqual(@as(u32, 1), cfg.stores);
    try std.testing.expectEqual(@as(?u8, 3), cfg.inputRatio());
    cfg.storeCcr(0, 1, 0x13);
    try std.testing.expectEqual(div.Source.hoco, cfg.source());
    try std.testing.expectEqual(@as(?u8, null), cfg.inputRatio());
    try std.testing.expectEqual(@as(u32, 2), cfg.stores);
}

test "pll config storeCcr2 rejects prohibited divider atomically and counts barriers" {
    var cfg: Config = .{};
    cfg.storeCcr2(0, 2, 0x0451);
    try std.testing.expectEqual(@as(u16, 0x0451), cfg.ccr2);
    try std.testing.expectEqual([3]?u8{ 2, 6, 5 }, cfg.outputRatios());
    cfg.storeCcr2(0, 2, 0x0450);
    try std.testing.expectEqual(@as(u16, 0x0451), cfg.ccr2);
    try std.testing.expectEqual(@as(u32, 1), cfg.prohibited_divider);
    cfg.storeCcr2(1, 1, 0x00);
    try std.testing.expectEqual(@as(u16, 0x0451), cfg.ccr2);
    try std.testing.expectEqual(@as(u32, 2), cfg.prohibited_divider);
    var idle_cfg: Config = .{};
    idle_cfg.refuseRunning();
    try std.testing.expect(!idle_cfg.quiet());
    try std.testing.expect(!idle_cfg.configured());
    try std.testing.expectEqual(@as(u32, 1), idle_cfg.dropped_running);
}

const std = @import("std");
