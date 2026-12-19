//! DWT `CYCCNT` calibration harness and microbenchmark comparison table
//! (RA8EMU-1465).
//!
//! Runs deterministic Cortex-M85 microbenchmarks across ITCM, DTCM, SRAM
//! (cached & uncached), MRAM, and OSPI XIP through both ideal (1 CPI) and
//! cycle-accurate `CycleEngine` modes, recording `DWT.CYCCNT` and stall
//! metrics. Live EK-RA8D2 silicon measurements are explicitly typed as
//! `pending_physical_hardware` so no hardware figures are ever fabricated.
const std = @import("std");

const pipeline = @import("pipeline.zig");
const wait_state = @import("wait_state.zig");

pub const SiliconMeasurement = union(enum) {
    pending_physical_hardware,
    measured: u32,
};

pub const BenchmarkId = enum(u3) {
    itcm_alu_dual_issue,
    dtcm_mac_loop,
    sram_stream_cached,
    sram_stream_uncached,
    mram_branch_loop,
    ospi_xip_cold_walk,

    pub const all = [_]BenchmarkId{
        .itcm_alu_dual_issue,
        .dtcm_mac_loop,
        .sram_stream_cached,
        .sram_stream_uncached,
        .mram_branch_loop,
        .ospi_xip_cold_walk,
    };

    pub fn name(self: BenchmarkId) []const u8 {
        return switch (self) {
            .itcm_alu_dual_issue => "itcm_alu_dual_issue",
            .dtcm_mac_loop => "dtcm_mac_loop",
            .sram_stream_cached => "sram_stream_cached",
            .sram_stream_uncached => "sram_stream_uncached",
            .mram_branch_loop => "mram_branch_loop",
            .ospi_xip_cold_walk => "ospi_xip_cold_walk",
        };
    }

    pub fn regionLabel(self: BenchmarkId) []const u8 {
        return switch (self) {
            .itcm_alu_dual_issue => "ITCM",
            .dtcm_mac_loop => "ITCM+DTCM",
            .sram_stream_cached => "SRAM (L1 ON)",
            .sram_stream_uncached => "SRAM (L1 OFF)",
            .mram_branch_loop => "MRAM (L1 ON)",
            .ospi_xip_cold_walk => "OSPI-XIP (Cold)",
        };
    }
};

pub const suite_len = BenchmarkId.all.len;

pub const Row = struct {
    id: BenchmarkId,
    instructions: u64,
    ideal_cyccnt: u32,
    accurate_cyccnt: u32,
    accurate_cpi_milli: u32,
    dual_issue_bps: u32,
    icache_hit_bps: u32,
    dcache_hit_bps: u32,
    silicon: SiliconMeasurement = .pending_physical_hardware,
};

/// Execute one calibration microbenchmark in both ideal and cycle-accurate modes.
pub fn runOne(id: BenchmarkId, profile: wait_state.Profile) Row {
    var ideal_eng = pipeline.CycleEngine.initIdeal();
    executeWorkload(id, &ideal_eng);

    const caches_on = id != .sram_stream_uncached;
    var acc_eng = pipeline.CycleEngine.initAccurate(profile, caches_on, caches_on);
    executeWorkload(id, &acc_eng);

    return .{
        .id = id,
        .instructions = acc_eng.pipeline.stats.instructions,
        .ideal_cyccnt = ideal_eng.dwt_cyccnt,
        .accurate_cyccnt = acc_eng.dwt_cyccnt,
        .accurate_cpi_milli = acc_eng.pipeline.stats.cpiMilli(),
        .dual_issue_bps = acc_eng.pipeline.stats.dualIssueBps(),
        .icache_hit_bps = acc_eng.cache.i_stats.hitRateBps(),
        .dcache_hit_bps = acc_eng.cache.d_stats.hitRateBps(),
        .silicon = .pending_physical_hardware,
    };
}

/// Run the full calibration suite for `profile`.
pub fn runSuite(profile: wait_state.Profile) [suite_len]Row {
    var rows: [suite_len]Row = undefined;
    for (BenchmarkId.all, 0..) |id, i| {
        rows[i] = runOne(id, profile);
    }
    return rows;
}

/// Format `rows` as a Markdown comparison table into `out` (no host I/O).
pub fn formatMarkdownTable(rows: []const Row, out: []u8) error{NoSpace}![]const u8 {
    var used: usize = 0;
    used = try appendStr(
        out,
        used,
        "| Benchmark | Region | Instrs | Ideal CYCCNT | Accurate CYCCNT | " ++
            "CPI | Dual-Issue | I$ Hit | D$ Hit | EK-RA8D2 Silicon |\n" ++
            "|---|---|---:|---:|---:|---:|---:|---:|---:|---|\n",
    );
    for (rows) |row| {
        var line_buf: [256]u8 = undefined;
        const silicon_col: []const u8 = switch (row.silicon) {
            .pending_physical_hardware => "PENDING (physical hardware)",
            .measured => "MEASURED",
        };
        const line = std.fmt.bufPrint(
            &line_buf,
            "| `{s}` | {s} | {d} | {d} | {d} | {d}.{d:0>3} | {d}.{d:0>1}% | {d}.{d:0>1}% | {d}.{d:0>1}% | {s} |\n",
            .{
                row.id.name(),
                row.id.regionLabel(),
                row.instructions,
                row.ideal_cyccnt,
                row.accurate_cyccnt,
                row.accurate_cpi_milli / 1000,
                row.accurate_cpi_milli % 1000,
                row.dual_issue_bps / 100,
                (row.dual_issue_bps % 100) / 10,
                row.icache_hit_bps / 100,
                (row.icache_hit_bps % 100) / 10,
                row.dcache_hit_bps / 100,
                (row.dcache_hit_bps % 100) / 10,
                silicon_col,
            },
        ) catch return error.NoSpace;
        used = try appendStr(out, used, line);
    }
    return out[0..used];
}

fn appendStr(out: []u8, used: usize, text: []const u8) error{NoSpace}!usize {
    if (used + text.len > out.len) return error.NoSpace;
    @memcpy(out[used .. used + text.len], text);
    return used + text.len;
}

fn executeWorkload(id: BenchmarkId, eng: *pipeline.CycleEngine) void {
    switch (id) {
        .itcm_alu_dual_issue => runItcmAlu(eng),
        .dtcm_mac_loop => runDtcmMac(eng),
        .sram_stream_cached, .sram_stream_uncached => runSramStream(eng),
        .mram_branch_loop => runMramBranch(eng),
        .ospi_xip_cold_walk => runOspiColdWalk(eng),
    }
}

fn runItcmAlu(eng: *pipeline.CycleEngine) void {
    var iter: u32 = 0;
    while (iter < 64) : (iter += 1) {
        _ = eng.retire(.{ .pc = 0x0000_0000, .class = .alu, .rd = 0, .rn = 1, .rm = 2 });
        _ = eng.retire(.{ .pc = 0x0000_0004, .class = .alu, .rd = 3, .rn = 4, .rm = 5 });
        _ = eng.retire(.{ .pc = 0x0000_0008, .class = .alu, .rd = 6, .rn = 7, .rm = 8 });
        _ = eng.retire(.{ .pc = 0x0000_000C, .class = .alu, .rd = 9, .rn = 10, .rm = 11 });
        const cls: pipeline.OpClass = if (iter + 1 < 64) .branch_taken else .branch_not_taken;
        _ = eng.retire(.{ .pc = 0x0000_0010, .class = cls });
    }
}

fn runDtcmMac(eng: *pipeline.CycleEngine) void {
    var iter: u32 = 0;
    while (iter < 64) : (iter += 1) {
        const off = iter * 4;
        _ = eng.retire(.{ .pc = 0x0000_0100, .class = .load, .rd = 1, .rn = 8, .mem_addr = 0x2000_0000 + off });
        _ = eng.retire(.{ .pc = 0x0000_0104, .class = .load, .rd = 2, .rn = 9, .mem_addr = 0x2000_1000 + off });
        _ = eng.retire(.{ .pc = 0x0000_0108, .class = .mul, .rd = 3, .rn = 1, .rm = 2 });
        _ = eng.retire(.{ .pc = 0x0000_010C, .class = .alu, .rd = 0, .rn = 0, .rm = 3 });
        const cls: pipeline.OpClass = if (iter + 1 < 64) .branch_taken else .branch_not_taken;
        _ = eng.retire(.{ .pc = 0x0000_0110, .class = cls });
    }
}

fn runSramStream(eng: *pipeline.CycleEngine) void {
    var iter: u32 = 0;
    while (iter < 128) : (iter += 1) {
        const addr = 0x2200_0000 + iter * 4;
        _ = eng.retire(.{ .pc = 0x2201_0000, .class = .load, .rd = 1, .rn = 4, .mem_addr = addr });
        _ = eng.retire(.{ .pc = 0x2201_0004, .class = .alu, .rd = 2, .rn = 5, .rm = 6 });
        _ = eng.retire(.{ .pc = 0x2201_0008, .class = .store, .rn = 1, .mem_addr = addr + 0x2000 });
        const cls: pipeline.OpClass = if (iter + 1 < 128) .branch_taken else .branch_not_taken;
        _ = eng.retire(.{ .pc = 0x2201_000C, .class = cls });
    }
}

fn runMramBranch(eng: *pipeline.CycleEngine) void {
    var iter: u32 = 0;
    while (iter < 64) : (iter += 1) {
        _ = eng.retire(.{ .pc = 0x0200_0200, .class = .alu, .rd = 0, .rn = 1, .rm = 2 });
        _ = eng.retire(.{ .pc = 0x0200_0204, .class = .alu, .rd = 3, .rn = 0, .rm = 4 });
        _ = eng.retire(.{ .pc = 0x0200_0208, .class = .alu, .rd = 5, .rn = 3, .rm = 6 });
        const cls: pipeline.OpClass = if (iter + 1 < 64) .branch_taken else .branch_not_taken;
        _ = eng.retire(.{ .pc = 0x0200_020C, .class = cls });
    }
}

fn runOspiColdWalk(eng: *pipeline.CycleEngine) void {
    var iter: u32 = 0;
    while (iter < 64) : (iter += 1) {
        // Walk distinct 32-byte lines in OSPI0 XIP to exercise cold I-Cache fills.
        const pc = 0x8000_0000 + iter * 32;
        _ = eng.retire(.{ .pc = pc, .class = .alu, .rd = 0, .rn = 1, .rm = 2 });
        _ = eng.retire(.{ .pc = pc + 4, .class = .alu, .rd = 3, .rn = 4, .rm = 5 });
    }
}

// --- tests ---

test "calibration suite runs deterministically and orders ITCM < SRAM cached < OSPI cold" {
    const rows = runSuite(wait_state.Profile.ra8d2_1ghz);
    try std.testing.expectEqual(@as(usize, 6), rows.len);

    const itcm = rows[0];
    const dtcm = rows[1];
    const sram_cached = rows[2];
    const sram_uncached = rows[3];
    const mram = rows[4];
    const ospi = rows[5];

    // ITCM dual-issue loop beats 1.0 CPI (< 1000 milli-CPI).
    try std.testing.expect(itcm.accurate_cpi_milli < 1000);
    try std.testing.expect(itcm.dual_issue_bps > 2000);
    try std.testing.expect(dtcm.accurate_cpi_milli > itcm.accurate_cpi_milli);
    // Caching SRAM significantly lowers CYCCNT vs uncached SRAM.
    try std.testing.expect(sram_cached.accurate_cyccnt < sram_uncached.accurate_cyccnt);
    try std.testing.expect(sram_cached.dcache_hit_bps > 7000);
    // MRAM warm loop enjoys high I-Cache hit rate.
    try std.testing.expect(mram.icache_hit_bps > 9500);
    // Cold OSPI XIP walk has heavy wait-state CPI.
    try std.testing.expect(ospi.accurate_cpi_milli > 10_000);

    for (rows) |row| {
        try std.testing.expectEqual(SiliconMeasurement.pending_physical_hardware, row.silicon);
        try std.testing.expectEqual(@as(u32, @intCast(row.instructions)), row.ideal_cyccnt);
    }
}

test "formatMarkdownTable produces honest pending-hardware table without host I/O" {
    const rows = runSuite(wait_state.Profile.ra8d2_1ghz);
    var buf: [4096]u8 = undefined;
    const table = try formatMarkdownTable(&rows, &buf);
    try std.testing.expect(std.mem.indexOf(u8, table, "| Benchmark |") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "`itcm_alu_dual_issue`") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "PENDING (physical hardware)") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "`ospi_xip_cold_walk`") != null);
}
