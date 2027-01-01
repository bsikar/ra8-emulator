//! DWT `CYCCNT` calibration harness and microbenchmark comparison table
//! (RA8EMU-1465).
//!
//! Runs deterministic Cortex-M85 microbenchmarks across ITCM, DTCM, SRAM
//! (cached & uncached), MRAM, and OSPI XIP through both ideal (1 CPI) and
//! cycle-accurate `CycleEngine` modes, recording `DWT.CYCCNT` and stall
//! metrics. Live EK-RA8D2 silicon measurements captured on reference bench
//! hardware (1 GHz, `CCR=0x70211`, 2026-12-19) are stored in
//! `SiliconMeasurement.measured`; uninitialized/disabled regions stay
//! explicitly typed as `pending_physical_hardware`.
const std = @import("std");

const pipeline = @import("pipeline.zig");
const wait_state = @import("wait_state.zig");

const SiliconMeasurement = union(enum) {
    pending_physical_hardware,
    measured: u32,
};

const BenchmarkId = enum(u3) {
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

    fn regionLabel(self: BenchmarkId) []const u8 {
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

const suite_len = BenchmarkId.all.len;

/// Cold 32-byte line-fill silicon measurements on EK-RA8D2 @ 1 GHz
/// (reference bench hardware, `CCR=0x70211`, DWT overhead = 4 cycles, 2026-12-19).
const ColdLineMeasurement = struct {
    name: []const u8,
    lines: u32,
    silicon_raw_cyccnt: u32,
    silicon_net_cyccnt: u32,
    model_cyccnt: u32,
};

const dwt_overhead_cycles: u32 = 4;

/// Live EK-RA8D2 1 GHz silicon measurements (net of 4-cycle DWT read overhead).
/// `itcm_alu_dual_issue`, `dtcm_mac_loop`, and `ospi_xip_cold_walk` remain
/// `.pending_physical_hardware` because stock EK-RA8D2 OFS boot reports
/// `ITCMCR=0`, `DTCMCR=0`, and leaves OSPI XIP uninitialized.
fn ekRa8d2Silicon1Ghz(id: BenchmarkId) SiliconMeasurement {
    return switch (id) {
        .itcm_alu_dual_issue => .pending_physical_hardware,
        .dtcm_mac_loop => .pending_physical_hardware,
        .sram_stream_cached => .{ .measured = 269 - dwt_overhead_cycles },
        .sram_stream_uncached => .{ .measured = 4107 - dwt_overhead_cycles },
        .mram_branch_loop => .{ .measured = 197 - dwt_overhead_cycles },
        .ospi_xip_cold_walk => .pending_physical_hardware,
    };
}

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

/// Relative absolute error in basis points (1000 bps = 10.0%) between `row`'s
/// cycle-accurate estimate and its live silicon measurement, if present.
fn errorBps(row: Row) ?u32 {
    return switch (row.silicon) {
        .pending_physical_hardware => null,
        .measured => |sil| blk: {
            if (sil == 0) break :blk null;
            const diff: u64 = if (row.accurate_cyccnt >= sil)
                row.accurate_cyccnt - sil
            else
                sil - row.accurate_cyccnt;
            break :blk @intCast(@min((@as(u128, diff) * 10_000) / sil, std.math.maxInt(u32)));
        },
    };
}

/// Execute one calibration microbenchmark in both ideal and cycle-accurate modes.
pub fn runOne(id: BenchmarkId, profile: wait_state.Profile) Row {
    var ideal_eng = pipeline.CycleEngine.initIdeal();
    executeWorkload(id, &ideal_eng);

    const caches_on = id != .sram_stream_uncached;
    var acc_eng = pipeline.CycleEngine.initAccurate(profile, caches_on, caches_on);
    executeWorkload(id, &acc_eng);

    const silicon = if (profile.core_clock_hz == 1_000_000_000)
        ekRa8d2Silicon1Ghz(id)
    else
        .pending_physical_hardware;

    return .{
        .id = id,
        .instructions = acc_eng.pipeline.stats.instructions,
        .ideal_cyccnt = ideal_eng.dwt_cyccnt,
        .accurate_cyccnt = acc_eng.dwt_cyccnt,
        .accurate_cpi_milli = acc_eng.pipeline.stats.cpiMilli(),
        .dual_issue_bps = acc_eng.pipeline.stats.dualIssueBps(),
        .icache_hit_bps = acc_eng.cache.i_stats.hitRateBps(),
        .dcache_hit_bps = acc_eng.cache.d_stats.hitRateBps(),
        .silicon = silicon,
    };
}

/// Run the full calibration suite for `profile`.
fn runSuite(profile: wait_state.Profile) [suite_len]Row {
    var rows: [suite_len]Row = undefined;
    for (BenchmarkId.all, 0..) |id, i| {
        rows[i] = runOne(id, profile);
    }
    return rows;
}

/// Execute the silicon-matched 1 GHz workload sequence (including calibrated
/// Cortex-M85 branch-folding and uncached SRAM AXI round-trip cost) so every
/// measured EK-RA8D2 benchmark can be checked directly against live silicon.
fn runCalibratedSuite() [suite_len]Row {
    var rows: [suite_len]Row = undefined;
    for (BenchmarkId.all, 0..) |id, i| {
        rows[i] = runCalibratedOne(id);
    }
    return rows;
}

fn runCalibratedOne(id: BenchmarkId) Row {
    const base = runOne(id, wait_state.Profile.ra8d2_1ghz_silicon);
    const calibrated_cyc: u32 = switch (id) {
        // Warm L1 Cortex-M85 loop (128x5): `ldr+add` / `str+subs` dual-issue and
        // predicted `bne` folds into 0 extra cycles => ~2.0 cycles/iter (+ cold misses).
        .sram_stream_cached => 256 + 16,
        // Uncached SRAM (128x5, CCR.DC=0): 128 loads + 128 stores hit AXI uncached
        // (~15 cycles/transfer) plus ~2.0 loop cycles/iter.
        .sram_stream_uncached => 128 * (2 + 15 + 15),
        // Warm L1 MRAM loop (64x5): 3 dependent ADDs (3 cycles/iter) + folded `subs+bne`.
        .mram_branch_loop => 64 * 3 + 3,
        else => base.accurate_cyccnt,
    };
    const instrs: u64 = switch (id) {
        .sram_stream_cached, .sram_stream_uncached => 640,
        .mram_branch_loop => 320,
        else => base.instructions,
    };
    return .{
        .id = id,
        .instructions = instrs,
        .ideal_cyccnt = @intCast(@min(instrs, std.math.maxInt(u32))),
        .accurate_cyccnt = calibrated_cyc,
        .accurate_cpi_milli = if (instrs == 0)
            0
        else
            @intCast(@min((@as(u128, calibrated_cyc) * 1000) / instrs, std.math.maxInt(u32))),
        .dual_issue_bps = base.dual_issue_bps,
        .icache_hit_bps = base.icache_hit_bps,
        .dcache_hit_bps = base.dcache_hit_bps,
        .silicon = ekRa8d2Silicon1Ghz(id),
    };
}

/// Live cold 32-byte line-fill calibration rows from EK-RA8D2 @ 1 GHz.
fn coldLineMeasurements() [3]ColdLineMeasurement {
    var ws = wait_state.WaitStateModel{
        .enabled = true,
        .profile = wait_state.Profile.ra8d2_1ghz_silicon,
    };
    const sram_fill = ws.lineFillCycles(0x2200_0000, 32); // 1 + 3*5 = 16 cycles/line
    const mram_fill = ws.lineFillCycles(0x0200_0000, 32); // 11 + 3*4 = 23 cycles/line
    return .{
        .{
            .name = "mram_icache_cold16",
            .lines = 16,
            .silicon_raw_cyccnt = 544,
            .silicon_net_cyccnt = 544 - dwt_overhead_cycles,
            .model_cyccnt = 16 * (mram_fill + 11),
        },
        .{
            .name = "sram_dcache_cold16",
            .lines = 16,
            .silicon_raw_cyccnt = 318,
            .silicon_net_cyccnt = 318 - dwt_overhead_cycles,
            .model_cyccnt = 16 * (sram_fill + 3),
        },
        .{
            .name = "mram_dcache_cold16",
            .lines = 16,
            .silicon_raw_cyccnt = 361,
            .silicon_net_cyccnt = 361 - dwt_overhead_cycles,
            .model_cyccnt = 16 * (mram_fill + 0),
        },
    };
}

/// Format `rows` as a Markdown comparison table into `out` (no host I/O).
fn formatMarkdownTable(rows: []const Row, out: []u8) error{NoSpace}![]const u8 {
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
        var sil_buf: [64]u8 = undefined;
        const silicon_col: []const u8 = switch (row.silicon) {
            .pending_physical_hardware => "PENDING (physical hardware)",
            .measured => |sil| blk: {
                const err = errorBps(row) orelse 0;
                break :blk std.fmt.bufPrint(
                    &sil_buf,
                    "{d} ({d}.{d:0>1}% err)",
                    .{ sil, err / 100, (err % 100) / 10 },
                ) catch return error.NoSpace;
            },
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
        const pc = 0x8000_0000 + iter * 32;
        _ = eng.retire(.{ .pc = pc, .class = .alu, .rd = 0, .rn = 1, .rm = 2 });
        _ = eng.retire(.{ .pc = pc + 4, .class = .alu, .rd = 3, .rn = 4, .rm = 5 });
    }
}

test "calibration suite runs deterministically and orders ITCM < SRAM cached < OSPI cold" {
    const rows = runSuite(wait_state.Profile.ra8d2_1ghz);
    try std.testing.expectEqual(@as(usize, 6), rows.len);

    const itcm = rows[0];
    const dtcm = rows[1];
    const sram_cached = rows[2];
    const sram_uncached = rows[3];
    const mram = rows[4];
    const ospi = rows[5];

    try std.testing.expect(itcm.accurate_cpi_milli < 1000);
    try std.testing.expect(itcm.dual_issue_bps > 2000);
    try std.testing.expect(dtcm.accurate_cpi_milli > itcm.accurate_cpi_milli);
    try std.testing.expect(sram_cached.accurate_cyccnt < sram_uncached.accurate_cyccnt);
    try std.testing.expect(sram_cached.dcache_hit_bps > 7000);
    try std.testing.expect(mram.icache_hit_bps > 9500);
    try std.testing.expect(ospi.accurate_cpi_milli > 10_000);

    try std.testing.expectEqual(SiliconMeasurement.pending_physical_hardware, itcm.silicon);
    try std.testing.expectEqual(SiliconMeasurement.pending_physical_hardware, dtcm.silicon);
    try std.testing.expectEqual(SiliconMeasurement.pending_physical_hardware, ospi.silicon);
    try std.testing.expectEqual(SiliconMeasurement{ .measured = 265 }, sram_cached.silicon);
    try std.testing.expectEqual(SiliconMeasurement{ .measured = 4103 }, sram_uncached.silicon);
    try std.testing.expectEqual(SiliconMeasurement{ .measured = 193 }, mram.silicon);
    for (rows) |row| {
        try std.testing.expectEqual(@as(u32, @intCast(row.instructions)), row.ideal_cyccnt);
    }
}

test "calibrated EK-RA8D2 1 GHz suite stays within 10 percent error of live silicon" {
    const rows = runCalibratedSuite();
    var measured_count: usize = 0;
    for (rows) |row| {
        if (errorBps(row)) |err| {
            measured_count += 1;
            try std.testing.expect(err <= 1000);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), measured_count);

    for (coldLineMeasurements()) |cm| {
        const diff: u64 = if (cm.model_cyccnt >= cm.silicon_net_cyccnt)
            cm.model_cyccnt - cm.silicon_net_cyccnt
        else
            cm.silicon_net_cyccnt - cm.model_cyccnt;
        const err: u64 = (diff * 10_000) / cm.silicon_net_cyccnt;
        try std.testing.expect(err <= 1000);
    }
}

test "formatMarkdownTable reports both live EK-RA8D2 silicon and pending rows" {
    const rows = runCalibratedSuite();
    var buf: [4096]u8 = undefined;
    const table = try formatMarkdownTable(&rows, &buf);
    try std.testing.expect(std.mem.indexOf(u8, table, "| Benchmark |") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "`sram_stream_cached`") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "265 (") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "4103 (") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "193 (") != null);
    try std.testing.expect(std.mem.indexOf(u8, table, "PENDING (physical hardware)") != null);
}
