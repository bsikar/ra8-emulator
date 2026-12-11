//! Covers src/board/sizing/nmt.zig: batched Marian ko-en decode traffic,
//! OSPI vs SDRAM placement, M85 vs Ethos-U55 FC offload, and 144-config sweep.
const std = @import("std");

const ra8 = @import("ra8");

const matrix = ra8.board.sizing.matrix;
const nmt = ra8.board.sizing.nmt;
const sweep = ra8.board.sizing.sweep;
const workload = ra8.board.sizing.workload;

test "ko-en decoder step weight traffic amortizes per token with batch size" {
    const ref = matrix.at(matrix.count - 1);
    const b1 = try nmt.runOne(.{ .batch_size = 1, .placement = .ospi, .compute = .m85 }, ref);
    const b8 = try nmt.runOne(.{ .batch_size = 8, .placement = .ospi, .compute = .m85 }, ref);
    const b32 = try nmt.runOne(.{ .batch_size = 32, .placement = .ospi, .compute = .m85 }, ref);
    const b64 = try nmt.runOne(.{ .batch_size = 64, .placement = .ospi, .compute = .m85 }, ref);

    // 4 SSRU decoder layers alone read > 7 MB (6.75 MiB) of int8 FC weights once per step.
    try std.testing.expect(b1.weight_bytes_per_step > 7_000_000);
    // Shortlist union grows gently with batch size, so weight bytes per token drops sharply.
    try std.testing.expect(b64.weight_bytes_per_step > b1.weight_bytes_per_step);
    try std.testing.expect(b8.weight_bytes_per_step / 8 < b1.weight_bytes_per_step / 4);
    try std.testing.expect(b32.weight_bytes_per_step / 32 < b8.weight_bytes_per_step / 8);
    try std.testing.expect(b64.weight_bytes_per_step / 64 < b32.weight_bytes_per_step / 32);

    // Per-page and per-chapter latency improve monotonically with batching.
    try std.testing.expect(b8.page_ns < b1.page_ns);
    try std.testing.expect(b32.page_ns < b8.page_ns);
    try std.testing.expect(b64.page_ns < b32.page_ns);
    try std.testing.expectEqual(b1.npu_ns + b1.cpu_ns + b1.stall_ns, b1.step_ns);
}

test "SDRAM placement cuts step time over OSPI and accounts for copy overhead and RAM footprint" {
    const ref = matrix.at(matrix.count - 1);
    const ospi = try nmt.runOne(.{ .batch_size = 32, .placement = .ospi, .compute = .u55 }, ref);
    const sdram = try nmt.runOne(.{ .batch_size = 32, .placement = .sdram, .compute = .u55 }, ref);

    try std.testing.expectEqual(@as(u64, 0), ospi.copy_to_sdram_ns);
    try std.testing.expect(sdram.copy_to_sdram_ns > 0);
    try std.testing.expect(sdram.step_ns < ospi.step_ns);
    try std.testing.expect(sdram.chapter_ns < ospi.chapter_ns);
    try std.testing.expect(sdram.sdram_high_bytes > ospi.sdram_high_bytes);
    try std.testing.expectEqual(ospi.weight_bytes_per_step, sdram.weight_bytes_per_step);
}

test "Ethos-U55 FC offload speeds up large-batch decode over M85-only execution" {
    const ref = matrix.at(matrix.count - 1);
    const m85 = try nmt.runOne(.{ .batch_size = 64, .placement = .sdram, .compute = .m85 }, ref);
    const npu = try nmt.runOne(.{ .batch_size = 64, .placement = .sdram, .compute = .u55 }, ref);

    try std.testing.expectEqual(@as(u64, 0), m85.npu_ns);
    try std.testing.expect(npu.npu_ns > 0);
    try std.testing.expect(npu.cpu_ns < m85.cpu_ns);
    try std.testing.expect(npu.step_ns < m85.step_ns);
    try std.testing.expectEqual(npu.npu_ns + npu.cpu_ns + npu.stall_ns, npu.step_ns);
}

test "full-vocabulary mode without shortlist scores all 64000 LM head rows" {
    const ref = matrix.at(matrix.count - 1);
    const sl = try nmt.runOne(.{ .batch_size = 8, .shortlist_per_bubble = 200 }, ref);
    const full = try nmt.runOne(.{ .batch_size = 8, .shortlist_per_bubble = 0 }, ref);

    try std.testing.expectEqual(@as(u64, 64_000), full.lm_head_rows);
    try std.testing.expect(sl.lm_head_rows < full.lm_head_rows);
    try std.testing.expect(full.weight_bytes_per_step > 30 * workload.mib);
    try std.testing.expect(full.step_ns > sl.step_ns);
}

test "144-config sweep orders fastest and slowest and computes headroom minimums" {
    var rows: [matrix.count]nmt.Row = undefined;
    try nmt.all(.{ .batch_size = 32, .placement = .ospi, .compute = .u55 }, null, &rows);
    const summary = nmt.summarize(&rows);
    try std.testing.expect(rows[summary.fastest].result.step_ns < rows[summary.slowest].result.step_ns);
    // 52,683,772 B (50.24 MiB) * 1.25 = 62.80 MiB fits cleanly in 64 MiB OSPI NOR.
    try std.testing.expectEqual(@as(?u64, 64 * workload.mib), summary.flash_min_bytes);
    try std.testing.expectEqual(@as(?u64, 16 * workload.mib), summary.sdram_min_bytes);

    const target = rows[summary.fastest].result.step_ns * 2;
    try nmt.all(.{ .batch_size = 32, .placement = .ospi, .compute = .u55 }, target, &rows);
    const judged = nmt.summarize(&rows);
    const pick = judged.slowest_meeting.?;
    try std.testing.expect(rows[pick].result.step_ns <= target);
    for (rows) |row| {
        if (row.meets) try std.testing.expect(row.result.step_ns <= rows[pick].result.step_ns);
        if (!row.meets) try std.testing.expect(row.result.step_ns > target);
    }

    // SDRAM placement ranks fastest/slowest by total chapter time (including OSPI->SDRAM copy).
    try nmt.all(.{ .batch_size = 32, .placement = .sdram, .compute = .u55 }, null, &rows);
    const sdram_sum = nmt.summarize(&rows);
    try std.testing.expect(rows[sdram_sum.fastest].result.page_ns <= rows[matrix.count - 1].result.page_ns);
    try std.testing.expect(rows[sdram_sum.slowest].result.page_ns >= rows[matrix.count - 1].result.page_ns);
}

test "invalid NMT workload parameters are rejected" {
    const ref = matrix.at(matrix.count - 1);
    try std.testing.expectError(error.BadBatch, nmt.runOne(.{ .batch_size = 0 }, ref));
    try std.testing.expectError(error.BadLength, nmt.runOne(.{ .tgt_len = 0 }, ref));
    try std.testing.expectError(error.BadRate, nmt.runOne(.{ .cpu_hz = 0 }, ref));
    try std.testing.expectError(error.BadModel, nmt.runOne(.{ .model = .{ .d_model = 0 } }, ref));
    _ = sweep.headroom_percent;
}
