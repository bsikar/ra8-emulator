//! Optional Cortex-M85 memory wait-state model for RA8D2 / RA8P1 (RA8EMU-1463).
//!
//! Models access latency across ITCM, DTCM, SRAM, MRAM, OSPI XIP, SDRAM,
//! peripheral MMIO, and PPB windows, folding Non-Secure IDAU aliases
//! (+0x1000_0000) onto their underlying physical memory class. Disabled by
//! default so ideal 1-cycle execution remains unchanged unless explicitly
//! opted into.
const std = @import("std");

const memmap = @import("../memmap.zig");

/// OSPI / XSPI XIP windows on RA8D2/RA8P1 (HUM Ch 45.3 / dotf/region.zig).
const ospi0_xip_base: u32 = 0x8000_0000;
const ospi0_xip_end: u32 = 0xA000_0000;
const ospi1_xip_base: u32 = 0xA000_0000;
const ospi1_xip_end: u32 = 0xC000_0000;

/// Peripheral MMIO windows (Secure 0x4000_0000, Non-Secure 0x5000_0000).
pub const periph_base: u32 = 0x4000_0000;
const periph_end: u32 = 0x6000_0000;

/// Architectural CPU0 ITCM/DTCM physical bank ceiling (128 KiB, part/map.zig).
const tcm_bank_limit: u32 = 0x0002_0000;

/// Physical memory class determining wait states and cacheability.
const RegionKind = enum(u4) {
    itcm,
    dtcm,
    sram,
    mram,
    ospi_xip,
    sdram,
    peripheral,
    ppb,
    unknown,

    pub const count = @typeInfo(RegionKind).@"enum".field_names.len;

    /// Whether accesses to this region are eligible for L1 I/D caching.
    pub fn cacheable(self: RegionKind) bool {
        return switch (self) {
            .sram, .mram, .ospi_xip, .sdram => true,
            .itcm, .dtcm, .peripheral, .ppb, .unknown => false,
        };
    }

    pub fn name(self: RegionKind) []const u8 {
        return switch (self) {
            .itcm => "ITCM",
            .dtcm => "DTCM",
            .sram => "SRAM",
            .mram => "MRAM",
            .ospi_xip => "OSPI-XIP",
            .sdram => "SDRAM",
            .peripheral => "Periph",
            .ppb => "PPB",
            .unknown => "Unknown",
        };
    }
};

/// Kind of bus transaction charged against the wait-state model.
pub const AccessKind = enum(u2) {
    fetch,
    load,
    store,
    line_fill,
};

/// Wait states (additional cycles beyond the 1-cycle base transfer) and
/// sequential burst beat costs for each memory region.
pub const Profile = struct {
    core_clock_hz: u32,
    itcm_ws: u16,
    dtcm_ws: u16,
    sram_ws: u16,
    mram_ws: u16,
    ospi_xip_ws: u16,
    ospi_burst_beat: u16,
    sdram_ws: u16,
    sdram_burst_beat: u16,
    periph_ws: u16,
    ppb_ws: u16,
    mram_burst_beat: u16,
    sram_burst_beat: u16,

    /// Ideal zero-wait-state profile (every access costs 0 extra stall cycles).
    pub const ideal: Profile = .{
        .core_clock_hz = 1_000_000_000,
        .itcm_ws = 0,
        .dtcm_ws = 0,
        .sram_ws = 0,
        .mram_ws = 0,
        .ospi_xip_ws = 0,
        .ospi_burst_beat = 0,
        .sdram_ws = 0,
        .sdram_burst_beat = 0,
        .periph_ws = 0,
        .ppb_ws = 0,
        .mram_burst_beat = 0,
        .sram_burst_beat = 0,
    };

    /// RA8D2 / RA8P1 Cortex-M85 @ 1 GHz nominal wait-state approximations.
    /// ITCM/DTCM run at full core clock (0 WS). System SRAM incurs 1 WS over
    /// the AXI/TCM bridge; MRAM requires wait states at 1 GHz; OSPI x8 XIP
    /// @ 166.67 MHz and SDRAM x32 @ 133 MHz incur bus-crossing + latency WS.
    pub const ra8d2_1ghz: Profile = .{
        .core_clock_hz = 1_000_000_000,
        .itcm_ws = 0,
        .dtcm_ws = 0,
        .sram_ws = 1,
        .mram_ws = 5,
        .ospi_xip_ws = 18,
        .ospi_burst_beat = 3,
        .sdram_ws = 10,
        .sdram_burst_beat = 2,
        .periph_ws = 4,
        .ppb_ws = 1,
        .mram_burst_beat = 2,
        .sram_burst_beat = 1,
    };

    /// Live EK-RA8D2 silicon-calibrated Cortex-M85 @ 1 GHz profile (RA8EMU-1465).
    /// Tuned against reference EK-RA8D2 bench hardware (`CCR=0x70211`, 1 GHz)
    /// DWT `CYCCNT` microbenchmarks (2026-12-19):
    /// - SRAM 32B cold D$ fill: ~19.6 cyc/line (314 net / 16 lines) -> 1+3*5=16 + pipe
    /// - MRAM 32B cold D$ fill: ~22.3 cyc/line (357 net / 16 lines) -> 11+3*4=23
    /// - MRAM 32B cold I$ fill: ~33.8 cyc/line (540 net / 16 lines) -> I$ prefetch/fill
    pub const ra8d2_1ghz_silicon: Profile = .{
        .core_clock_hz = 1_000_000_000,
        .itcm_ws = 0,
        .dtcm_ws = 0,
        .sram_ws = 1,
        .mram_ws = 11,
        .ospi_xip_ws = 18,
        .ospi_burst_beat = 3,
        .sdram_ws = 10,
        .sdram_burst_beat = 2,
        .periph_ws = 4,
        .ppb_ws = 1,
        .mram_burst_beat = 4,
        .sram_burst_beat = 5,
    };

    /// RA8D2 / RA8P1 Cortex-M85 @ 480 MHz lower-clock profile (fewer MRAM/XIP WS).
    pub const ra8d2_480mhz: Profile = .{
        .core_clock_hz = 480_000_000,
        .itcm_ws = 0,
        .dtcm_ws = 0,
        .sram_ws = 1,
        .mram_ws = 3,
        .ospi_xip_ws = 10,
        .ospi_burst_beat = 2,
        .sdram_ws = 6,
        .sdram_burst_beat = 1,
        .periph_ws = 3,
        .ppb_ws = 1,
        .mram_burst_beat = 1,
        .sram_burst_beat = 1,
    };

    /// First-beat wait states for `region`.
    fn waitStates(self: Profile, region: RegionKind) u16 {
        return switch (region) {
            .itcm => self.itcm_ws,
            .dtcm => self.dtcm_ws,
            .sram => self.sram_ws,
            .mram => self.mram_ws,
            .ospi_xip => self.ospi_xip_ws,
            .sdram => self.sdram_ws,
            .peripheral => self.periph_ws,
            .ppb => self.ppb_ws,
            .unknown => self.periph_ws,
        };
    }

    /// Additional cycles per 8-byte AXI burst beat during a cache line fill.
    fn burstBeat(self: Profile, region: RegionKind) u16 {
        return switch (region) {
            .itcm, .dtcm => 0,
            .sram => self.sram_burst_beat,
            .mram => self.mram_burst_beat,
            .ospi_xip => self.ospi_burst_beat,
            .sdram => self.sdram_burst_beat,
            .peripheral, .ppb, .unknown => self.periph_ws,
        };
    }
};

/// Per-region access and wait-state telemetry counters.
const RegionStats = struct {
    accesses: u64 = 0,
    stall_cycles: u64 = 0,
};

/// Classify an RA8D2/RA8P1 address into its physical memory region,
/// handling both Secure and Non-Secure aliases.
pub fn classify(addr: u32) RegionKind {
    if (addr >= memmap.itcm_base and addr < memmap.itcm_base + tcm_bank_limit) return .itcm;
    if (addr >= memmap.dtcm_base and addr < memmap.dtcm_base + tcm_bank_limit) return .dtcm;
    if (inRange(addr, memmap.mram_base, memmap.mram_end) or
        inRange(addr, memmap.ns_mram_base, memmap.ns_mram_end)) return .mram;
    if (inRange(addr, memmap.sram_base, memmap.sram_end) or
        inRange(addr, memmap.ns_sram_base, memmap.ns_sram_end)) return .sram;
    if (inRange(addr, memmap.sdram_base, memmap.sdram_end) or
        inRange(addr, memmap.ns_sdram_base, memmap.ns_sdram_end)) return .sdram;
    if (inRange(addr, ospi0_xip_base, ospi0_xip_end) or
        inRange(addr, ospi1_xip_base, ospi1_xip_end)) return .ospi_xip;
    if (inRange(addr, periph_base, periph_end)) return .peripheral;
    if (addr >= memmap.ppb_base and addr < memmap.ppb_base + memmap.ppb_size) return .ppb;
    return .unknown;
}

fn inRange(addr: u32, start: u32, end: u32) bool {
    return addr >= start and addr < end;
}

/// Optional wait-state model tracking per-region stalls.
pub const WaitStateModel = struct {
    enabled: bool = false,
    profile: Profile = Profile.ra8d2_1ghz,
    stats: [RegionKind.count]RegionStats = @splat(.{}),

    /// Reset all counters while keeping configuration intact.
    pub fn resetStats(self: *WaitStateModel) void {
        self.stats = @splat(.{});
    }

    /// Extra stall cycles incurred by a single non-cached access at `addr`.
    /// Returns 0 when the timing model is disabled.
    pub fn accessStall(self: *WaitStateModel, addr: u32, kind: AccessKind, bytes: u16) u32 {
        const region = classify(addr);
        const idx = @backingInt(region);
        self.stats[idx].accesses += 1;
        if (!self.enabled) return 0;
        const stall: u32 = switch (kind) {
            .line_fill => self.lineFillStallFor(region, bytes),
            .fetch, .load, .store => self.singleBeatStall(region, bytes),
        };
        self.stats[idx].stall_cycles += stall;
        return stall;
    }

    /// Stall cycles to fill or write back a cache line of `line_bytes` (e.g. 32 B)
    /// over a 64-bit (8-byte) AXI bus.
    pub fn lineFillCycles(self: *WaitStateModel, addr: u32, line_bytes: u16) u32 {
        return self.accessStall(addr, .line_fill, line_bytes);
    }

    /// Total wait-state stall cycles summed across every region.
    fn totalStallCycles(self: WaitStateModel) u64 {
        var total: u64 = 0;
        for (self.stats) |s| {
            total +|= s.stall_cycles;
        }
        return total;
    }

    /// Telemetry snapshot for `region`.
    fn regionStats(self: WaitStateModel, region: RegionKind) RegionStats {
        return self.stats[@backingInt(region)];
    }

    fn singleBeatStall(self: WaitStateModel, region: RegionKind, bytes: u16) u32 {
        const first: u32 = self.profile.waitStates(region);
        const beats: u32 = @max(@as(u32, 1), (@as(u32, bytes) + 7) / 8);
        return first +| (beats - 1) *| @as(u32, self.profile.burstBeat(region));
    }

    fn lineFillStallFor(self: WaitStateModel, region: RegionKind, line_bytes: u16) u32 {
        const first: u32 = self.profile.waitStates(region);
        const beats: u32 = @max(@as(u32, 1), (@as(u32, line_bytes) + 7) / 8);
        return first +| (beats - 1) *| @as(u32, self.profile.burstBeat(region));
    }
};

test "classify maps Secure and Non-Secure aliases across all RA8D2 regions" {
    try std.testing.expectEqual(RegionKind.itcm, classify(0x0000_0100));
    try std.testing.expectEqual(RegionKind.dtcm, classify(0x2000_4000));
    try std.testing.expectEqual(RegionKind.mram, classify(0x0200_0000));
    try std.testing.expectEqual(RegionKind.mram, classify(0x1200_8000));
    try std.testing.expectEqual(RegionKind.sram, classify(0x2200_0000));
    try std.testing.expectEqual(RegionKind.sram, classify(0x3210_0200));
    try std.testing.expectEqual(RegionKind.sdram, classify(0x6800_0000));
    try std.testing.expectEqual(RegionKind.sdram, classify(0x7800_1000));
    try std.testing.expectEqual(RegionKind.ospi_xip, classify(0x8000_0000));
    try std.testing.expectEqual(RegionKind.ospi_xip, classify(0x9000_1234));
    try std.testing.expectEqual(RegionKind.peripheral, classify(0x4000_0000));
    try std.testing.expectEqual(RegionKind.peripheral, classify(0x5000_1000));
    try std.testing.expectEqual(RegionKind.ppb, classify(0xE000_ED00));
}

test "disabled wait-state model charges zero stall cycles while counting accesses" {
    var model: WaitStateModel = .{ .enabled = false };
    try std.testing.expectEqual(@as(u32, 0), model.accessStall(0x8000_0000, .fetch, 4));
    try std.testing.expectEqual(@as(u32, 0), model.lineFillCycles(0x0200_0000, 32));
    try std.testing.expectEqual(@as(u64, 0), model.totalStallCycles());
    try std.testing.expectEqual(@as(u64, 1), model.regionStats(.ospi_xip).accesses);
    try std.testing.expectEqual(@as(u64, 1), model.regionStats(.mram).accesses);
}

test "enabled 1 GHz profile orders latency ITCM/DTCM < SRAM < MRAM < SDRAM < OSPI XIP" {
    var model: WaitStateModel = .{ .enabled = true, .profile = Profile.ra8d2_1ghz };
    const itcm = model.accessStall(0x0000_0000, .fetch, 4);
    const dtcm = model.accessStall(0x2000_0000, .load, 4);
    const sram = model.accessStall(0x2200_0000, .load, 4);
    const mram = model.accessStall(0x0200_0000, .fetch, 4);
    const sdram = model.accessStall(0x6800_0000, .load, 4);
    const ospi = model.accessStall(0x8000_0000, .fetch, 4);

    try std.testing.expectEqual(@as(u32, 0), itcm);
    try std.testing.expectEqual(@as(u32, 0), dtcm);
    try std.testing.expect(sram > dtcm);
    try std.testing.expect(mram > sram);
    try std.testing.expect(sdram > mram);
    try std.testing.expect(ospi > sdram);
    try std.testing.expectEqual(@as(u64, sram + mram + sdram + ospi), model.totalStallCycles());
}

test "32-byte cache line fill adds burst beats on top of first-beat wait states" {
    var model: WaitStateModel = .{ .enabled = true, .profile = Profile.ra8d2_1ghz };
    const ospi_fill = model.lineFillCycles(0x8000_0020, 32);
    // 32 B / 8 B = 4 beats => 18 + 3 * 3 = 27 cycles.
    try std.testing.expectEqual(@as(u32, 27), ospi_fill);
    const mram_fill = model.lineFillCycles(0x0200_0040, 32);
    // 5 + 3 * 2 = 11 cycles.
    try std.testing.expectEqual(@as(u32, 11), mram_fill);
}

test "totalStallCycles saturates across regions without overflowing u64" {
    var model: WaitStateModel = .{ .enabled = true };
    model.stats[0].stall_cycles = std.math.maxInt(u64) - 5;
    model.stats[1].stall_cycles = 100;
    try std.testing.expectEqual(std.math.maxInt(u64), model.totalStallCycles());
}
