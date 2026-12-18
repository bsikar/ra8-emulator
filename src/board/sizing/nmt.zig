//! Batched Marian NMT decode workload for the external-memory sizing sweep.
//!
//! Models the int8 Bergamot v2.1 ko-en SSRU decoder (d_model=384, d_ff=1536,
//! 4 SSRU decoder layers, 64,000-token vocabulary with optional lexical
//! shortlist) streaming weights from OSPI NOR or SDRAM through
//! `external.Fabric`, comparing Cortex-M85-only execution against Ethos-U55
//! fully-connected offload across batch sizes and memory configurations.
const std = @import("std");

const external = @import("../external/memory.zig");
const matrix = @import("matrix.zig");
const sweep = @import("sweep.zig");
const workload = @import("workload.zig");

pub const default_batches = [_]u16{ 1, 8, 32, 64 };

pub const Placement = enum {
    ospi,
    sdram,

    pub fn kind(self: Placement) external.Kind {
        return if (self == .ospi) .ospi else .sdram;
    }
};

pub const Compute = enum {
    m85,
    u55,

    pub fn fcInitiator(self: Compute) external.Initiator {
        return if (self == .m85) .cpu0 else .ethos_u55;
    }
};

/// Geometry and container sizes of the int8 Marian SSRU model.
/// Defaults match the converted Bergamot v2.1 ko-en model.
pub const Model = struct {
    d_model: u32 = 384,
    d_ff: u32 = 1536,
    num_heads: u16 = 8,
    num_enc_layers: u16 = 6,
    num_dec_layers: u16 = 4,
    vocab_size: u32 = 64_000,
    /// Full serialized TMNT image (weights + embedded shortlist).
    model_bytes: u64 = 52_683_772,
    weights_bytes: u64 = 44_317_696,
    shortlist_bytes: u64 = 8_361_480,
    shortlist_first_k: u32 = 50,
};

pub const Spec = struct {
    model: Model = .{},
    batch_size: u16 = 1,
    placement: Placement = .ospi,
    compute: Compute = .m85,
    src_len: u16 = 16,
    tgt_len: u16 = 16,
    bubbles_per_page: u16 = 8,
    pages_per_chapter: u16 = 20,
    /// Per-bubble lexical shortlist candidate count (0 disables shortlist -> full vocab).
    shortlist_per_bubble: u32 = 200,
    chunk_bytes: u64 = 64 * workload.kib,
    cpu_hz: u64 = 1_000_000_000,
    /// Sustained Helium MVE int8 dot-product MACs per cycle on Cortex-M85.
    cpu_macs_per_cycle: u64 = 6,
    npu_hz: u64 = 500_000_000,
    npu_macs_per_cycle: u64 = 256,

    pub fn validate(self: Spec) Error!void {
        if (self.batch_size == 0 or self.batch_size > 256) return Error.BadBatch;
        if (self.src_len == 0 or self.tgt_len == 0) return Error.BadLength;
        if (self.bubbles_per_page == 0 or self.pages_per_chapter == 0) return Error.BadLength;
        if (self.model.d_model == 0 or self.model.d_ff == 0 or self.model.num_dec_layers == 0) return Error.BadModel;
        const m = self.model;
        if (m.vocab_size == 0 or m.model_bytes == 0 or m.model_bytes > matrix.ospi_max_bytes) {
            return Error.BadModel;
        }
        if (self.chunk_bytes == 0 or self.cpu_hz == 0 or self.cpu_macs_per_cycle == 0) return Error.BadRate;
        if (self.npu_hz == 0 or self.npu_macs_per_cycle == 0) return Error.BadRate;
    }

    /// Number of LM-head vocabulary rows scored in one batched decoder step.
    /// Zero shortlist scores the full vocabulary; a positive shortlist models
    /// the deterministic merged union of active bubbles' sorted shortlists.
    pub fn lmHeadRows(self: Spec) u64 {
        const vocab: u64 = self.model.vocab_size;
        if (self.shortlist_per_bubble == 0) return vocab;
        const first_k: u64 = @min(self.model.shortlist_first_k, self.shortlist_per_bubble);
        const tail: u64 = self.shortlist_per_bubble - first_k;
        var rows: u64 = first_k;
        for (0..self.batch_size) |i| {
            const added = tail / (1 + i / 4);
            rows += @max(@as(u64, 1), added);
            if (rows >= vocab) return vocab;
        }
        return @min(rows, vocab);
    }

    /// Working SDRAM arena required for cross-KV caches, SSRU cells, batch
    /// activations, and shortlist tables (matching the batched Marian planner).
    pub fn workspaceBytes(self: Spec) u64 {
        const b: u64 = self.batch_size;
        const d: u64 = self.model.d_model;
        const d_ff: u64 = self.model.d_ff;
        const dec: u64 = self.model.num_dec_layers;
        const src: u64 = self.src_len;
        const cross_kv = b * dec * src * d * 2 * 4;
        const ssru_cell = b * dec * d * 4;
        const acts = b * (6 * d + d_ff) * 4;
        const quant = b * @max(d, d_ff);
        const sl_cap: u64 = if (self.shortlist_per_bubble == 0) 0 else self.shortlist_per_bubble;
        const sl_ids = b * sl_cap * 4;
        return cross_kv + ssru_cell + acts + quant + sl_ids;
    }

    pub fn chapterBubbles(self: Spec) u64 {
        return @as(u64, self.pages_per_chapter) * @as(u64, self.bubbles_per_page);
    }

    pub fn chapterSteps(self: Spec) u64 {
        const bubbles = self.chapterBubbles();
        const batches = (bubbles + self.batch_size - 1) / self.batch_size;
        return batches * self.tgt_len;
    }
};

pub const Error = error{ BadBatch, BadLength, BadModel, BadRate };

pub const StepResult = struct {
    step_ns: u64 = 0,
    npu_ns: u64 = 0,
    cpu_ns: u64 = 0,
    stall_ns: u64 = 0,
    weight_bytes_per_step: u64 = 0,
    sdram_bytes_per_step: u64 = 0,
    flash_high_bytes: u64 = 0,
    sdram_high_bytes: u64 = 0,
    copy_to_sdram_ns: u64 = 0,
    page_ns: u64 = 0,
    chapter_ns: u64 = 0,
    lm_head_rows: u64 = 0,
};

pub const Row = struct {
    config: external.Config,
    result: StepResult,
    meets: bool,
};

pub const Summary = struct {
    flash_min_bytes: ?u64,
    sdram_min_bytes: ?u64,
    fastest: usize,
    slowest: usize,
    slowest_meeting: ?usize,
};

const StepTraffic = struct {
    embed_bytes: u64,
    layer_fc_bytes: u64,
    layer_aux_bytes: u64,
    final_ln_bytes: u64,
    lm_fc_bytes: u64,
    lm_bias_bytes: u64,
    layer_sdram_read: u64,
    layer_sdram_write: u64,
    non_fc_cpu_cycles: u64,
};

const RunCtx = struct {
    spec: Spec,
    layout: external.Layout,
    region: external.Kind,
    fc_chunk_mem_ns: u64,
    res: StepResult,
};

/// Run one NMT batched decoder step against `config` through `external.Fabric`.
pub fn runOne(spec: Spec, config: external.Config) !StepResult {
    try spec.validate();
    const layout = try external.Layout.init(config);
    const traffic = stepTraffic(spec);
    const region = spec.placement.kind();
    const init = spec.compute.fcInitiator();
    var ctx: RunCtx = .{
        .spec = spec,
        .layout = layout,
        .region = region,
        .fc_chunk_mem_ns = meterOnce(layout, region, init, .read, spec.chunk_bytes),
        .res = .{
            .lm_head_rows = spec.lmHeadRows(),
            .flash_high_bytes = spec.model.model_bytes,
            .sdram_high_bytes = spec.workspaceBytes() +
                if (spec.placement == .sdram) spec.model.model_bytes else 0,
        },
    };
    var now: u64 = 0;
    now = addStall(&ctx, meterSpan(layout, region, .cpu0, .read, traffic.embed_bytes, spec.chunk_bytes), now);
    for (0..spec.model.num_dec_layers) |_| {
        now = runLayer(&ctx, traffic, now);
    }
    now = addStall(&ctx, meterSpan(layout, region, .cpu0, .read, traffic.final_ln_bytes, spec.chunk_bytes), now);
    now = runFc(&ctx, traffic.lm_fc_bytes, traffic.lm_bias_bytes, now);

    const non_fc_ns = nanos(traffic.non_fc_cpu_cycles, spec.cpu_hz);
    ctx.res.cpu_ns += non_fc_ns;
    now += non_fc_ns;
    ctx.res.step_ns = now;

    const layer_total = (traffic.layer_fc_bytes + traffic.layer_aux_bytes) * spec.model.num_dec_layers;
    ctx.res.weight_bytes_per_step = traffic.embed_bytes + layer_total +
        traffic.final_ln_bytes + traffic.lm_fc_bytes + traffic.lm_bias_bytes;
    const layer_sdram = (traffic.layer_sdram_read + traffic.layer_sdram_write) * spec.model.num_dec_layers;
    ctx.res.sdram_bytes_per_step = layer_sdram +
        if (spec.placement == .sdram) ctx.res.weight_bytes_per_step else 0;
    ctx.res.copy_to_sdram_ns = if (spec.placement == .sdram) measureCopy(spec, layout) else 0;
    ctx.res.chapter_ns = ctx.res.copy_to_sdram_ns + spec.chapterSteps() * ctx.res.step_ns;
    ctx.res.page_ns = ctx.res.chapter_ns / spec.pages_per_chapter;
    return ctx.res;
}

/// Evaluate `spec` across all 144 RA8P1 external-memory configurations.
pub fn all(spec: Spec, target_ns: ?u64, rows: *[matrix.count]Row) !void {
    for (rows, 0..) |*row, index| {
        const config = matrix.at(index);
        const result = try runOne(spec, config);
        const meets = if (target_ns) |target| result.step_ns <= target else true;
        row.* = .{ .config = config, .result = result, .meets = meets };
    }
}

pub fn summarize(rows: []const Row) Summary {
    var summary: Summary = .{
        .flash_min_bytes = sweep.fitSize(rows[0].result.flash_high_bytes, matrix.ospi_max_bytes),
        .sdram_min_bytes = sweep.fitSize(rows[0].result.sdram_high_bytes, matrix.sdram_max_bytes),
        .fastest = 0,
        .slowest = 0,
        .slowest_meeting = null,
    };
    for (rows, 0..) |row, index| {
        if (isFaster(row.result, rows[summary.fastest].result)) summary.fastest = index;
        if (isFaster(rows[summary.slowest].result, row.result)) summary.slowest = index;
        if (!row.meets) continue;
        const slower = if (summary.slowest_meeting) |best| row.result.step_ns > rows[best].result.step_ns else true;
        if (slower) summary.slowest_meeting = index;
    }
    return summary;
}

fn isFaster(a: StepResult, b: StepResult) bool {
    return a.chapter_ns < b.chapter_ns or (a.chapter_ns == b.chapter_ns and a.step_ns < b.step_ns);
}

fn stepTraffic(spec: Spec) StepTraffic {
    const b: u64 = spec.batch_size;
    const d: u64 = spec.model.d_model;
    const d_ff: u64 = spec.model.d_ff;
    const dec: u64 = spec.model.num_dec_layers;
    const src: u64 = spec.src_len;
    const lm_rows = spec.lmHeadRows();

    // Per SSRU decoder layer: 4 [d, d] matrices (rnn_W, rnn_Wf, W_q, W_o)
    // plus 2 FFN matrices ([d_ff, d] and [d, d_ff]).
    const layer_fc = 4 * d * d + 2 * d * d_ff;
    // 3 LayerNorm pairs (2*d f32 each) + 5 bias vectors (4*d + d_ff f32).
    const layer_aux = (3 * 2 * d + 4 * d + d_ff) * 4;
    // Cross-KV reads (2 * src_len * d f32) + activation scratch per layer.
    const sdram_read = b * (2 * src * d + 3 * d + d_ff) * 4;
    const sdram_write = b * (3 * d + d_ff) * 4;
    // Non-FC CPU ops: LayerNorms, quantization, SSRU gate, cross-attention
    // dot/softmax, ReLU, and final argmax across all active lanes.
    const per_layer_ops = b * (3 * 16 * d + 24 * d + 2 * src * d * 4 + 2 * d_ff);
    const lm_overhead = b * (16 * d + lm_rows * 4);
    return .{
        .embed_bytes = b * (d + d * 4),
        .layer_fc_bytes = layer_fc,
        .layer_aux_bytes = layer_aux,
        .final_ln_bytes = 2 * d * 4,
        .lm_fc_bytes = lm_rows * d,
        .lm_bias_bytes = lm_rows * 4,
        .layer_sdram_read = sdram_read,
        .layer_sdram_write = sdram_write,
        .non_fc_cpu_cycles = dec * per_layer_ops + lm_overhead,
    };
}

fn runLayer(ctx: *RunCtx, traffic: StepTraffic, start: u64) u64 {
    var now = runFc(ctx, traffic.layer_fc_bytes, traffic.layer_aux_bytes, start);
    const r_ns = meterSpan(ctx.layout, .sdram, .cpu0, .read, traffic.layer_sdram_read, ctx.spec.chunk_bytes);
    now = addStall(ctx, r_ns, now);
    const w_ns = meterSpan(ctx.layout, .sdram, .cpu0, .write, traffic.layer_sdram_write, ctx.spec.chunk_bytes);
    return addStall(ctx, w_ns, now);
}

fn runFc(ctx: *RunCtx, fc_weight_bytes: u64, aux_bytes: u64, start: u64) u64 {
    var now = start;
    const spec = ctx.spec;
    const full_fc = fc_weight_bytes / spec.chunk_bytes;
    if (full_fc > 0) {
        now = accountFcChunk(ctx, spec.chunk_bytes, ctx.fc_chunk_mem_ns, full_fc, now);
    }
    var fc_left = fc_weight_bytes % spec.chunk_bytes;
    var left = fc_left + aux_bytes;
    const initiator = spec.compute.fcInitiator();
    while (left > 0) {
        const bytes = @min(spec.chunk_bytes, left);
        const fc_bytes = @min(bytes, fc_left);
        const mem_ns = if (bytes == spec.chunk_bytes)
            ctx.fc_chunk_mem_ns
        else
            meterOnce(ctx.layout, ctx.region, initiator, .read, bytes);
        now = accountFcChunk(ctx, fc_bytes, mem_ns, 1, now);
        left -= bytes;
        fc_left -= fc_bytes;
    }
    return now;
}

fn accountFcChunk(ctx: *RunCtx, fc_bytes: u64, mem_ns: u64, repeat: u64, start: u64) u64 {
    const spec = ctx.spec;
    const macs = fc_bytes * spec.batch_size;
    switch (spec.compute) {
        .m85 => {
            const cycles = (macs + spec.cpu_macs_per_cycle - 1) / spec.cpu_macs_per_cycle;
            const compute_ns = nanos(cycles, spec.cpu_hz);
            ctx.res.cpu_ns += compute_ns * repeat;
            ctx.res.stall_ns += mem_ns * repeat;
            return start + (compute_ns + mem_ns) * repeat;
        },
        .u55 => {
            const cycles = (macs + spec.npu_macs_per_cycle - 1) / spec.npu_macs_per_cycle;
            const compute_ns = nanos(cycles, spec.npu_hz);
            const chunk_ns = @max(compute_ns, mem_ns);
            ctx.res.npu_ns += compute_ns * repeat;
            ctx.res.stall_ns += (chunk_ns - compute_ns) * repeat;
            return start + chunk_ns * repeat;
        },
    }
}

fn addStall(ctx: *RunCtx, mem_ns: u64, start: u64) u64 {
    ctx.res.stall_ns += mem_ns;
    return start + mem_ns;
}

fn meterOnce(
    layout: external.Layout,
    region: external.Kind,
    initiator: external.Initiator,
    dir: external.Direction,
    bytes: u64,
) u64 {
    if (bytes == 0) return 0;
    var fabric = external.Fabric.init(layout);
    fabric.note(initiator, .{ .kind = region, .offset = 0 }, dir, @intCast(bytes));
    return fabric.takePending(initiator);
}

fn meterSpan(
    layout: external.Layout,
    region: external.Kind,
    initiator: external.Initiator,
    dir: external.Direction,
    bytes: u64,
    chunk_bytes: u64,
) u64 {
    if (bytes == 0) return 0;
    const full = bytes / chunk_bytes;
    const tail = bytes % chunk_bytes;
    var total: u64 = 0;
    if (full > 0) total += full * meterOnce(layout, region, initiator, dir, chunk_bytes);
    if (tail > 0) total += meterOnce(layout, region, initiator, dir, tail);
    return total;
}

fn measureCopy(spec: Spec, layout: external.Layout) u64 {
    const full = spec.model.model_bytes / spec.chunk_bytes;
    const tail = spec.model.model_bytes % spec.chunk_bytes;
    var total: u64 = 0;
    if (full > 0) total += full * meterCopyChunk(layout, spec.chunk_bytes);
    if (tail > 0) total += meterCopyChunk(layout, tail);
    return total;
}

fn meterCopyChunk(layout: external.Layout, bytes: u64) u64 {
    var fabric = external.Fabric.init(layout);
    fabric.note(.cpu0, .{ .kind = .ospi, .offset = 0 }, .read, @intCast(bytes));
    fabric.note(.cpu0, .{ .kind = .sdram, .offset = 0 }, .write, @intCast(bytes));
    return fabric.takePending(.cpu0);
}

fn nanos(cycles: u64, hz: u64) u64 {
    const product = @as(u128, cycles) * external.wall_hz;
    const value = (product + hz - 1) / hz;
    return std.math.cast(u64, value) orelse std.math.maxInt(u64);
}

test "ko-en decoder step weight traffic amortizes per token with batch size" {
    const ref = matrix.at(matrix.count - 1);
    const b1 = try runOne(.{ .batch_size = 1, .placement = .ospi, .compute = .m85 }, ref);
    const b8 = try runOne(.{ .batch_size = 8, .placement = .ospi, .compute = .m85 }, ref);
    const b32 = try runOne(.{ .batch_size = 32, .placement = .ospi, .compute = .m85 }, ref);
    const b64 = try runOne(.{ .batch_size = 64, .placement = .ospi, .compute = .m85 }, ref);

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
    const ospi = try runOne(.{ .batch_size = 32, .placement = .ospi, .compute = .u55 }, ref);
    const sdram = try runOne(.{ .batch_size = 32, .placement = .sdram, .compute = .u55 }, ref);

    try std.testing.expectEqual(@as(u64, 0), ospi.copy_to_sdram_ns);
    try std.testing.expect(sdram.copy_to_sdram_ns > 0);
    try std.testing.expect(sdram.step_ns < ospi.step_ns);
    try std.testing.expect(sdram.chapter_ns < ospi.chapter_ns);
    try std.testing.expect(sdram.sdram_high_bytes > ospi.sdram_high_bytes);
    try std.testing.expectEqual(ospi.weight_bytes_per_step, sdram.weight_bytes_per_step);
}

test "Ethos-U55 FC offload speeds up large-batch decode over M85-only execution" {
    const ref = matrix.at(matrix.count - 1);
    const m85 = try runOne(.{ .batch_size = 64, .placement = .sdram, .compute = .m85 }, ref);
    const npu = try runOne(.{ .batch_size = 64, .placement = .sdram, .compute = .u55 }, ref);

    try std.testing.expectEqual(@as(u64, 0), m85.npu_ns);
    try std.testing.expect(npu.npu_ns > 0);
    try std.testing.expect(npu.cpu_ns < m85.cpu_ns);
    try std.testing.expect(npu.step_ns < m85.step_ns);
    try std.testing.expectEqual(npu.npu_ns + npu.cpu_ns + npu.stall_ns, npu.step_ns);
}

test "full-vocabulary mode without shortlist scores all 64000 LM head rows" {
    const ref = matrix.at(matrix.count - 1);
    const sl = try runOne(.{ .batch_size = 8, .shortlist_per_bubble = 200 }, ref);
    const full = try runOne(.{ .batch_size = 8, .shortlist_per_bubble = 0 }, ref);

    try std.testing.expectEqual(@as(u64, 64_000), full.lm_head_rows);
    try std.testing.expect(sl.lm_head_rows < full.lm_head_rows);
    try std.testing.expect(full.weight_bytes_per_step > 30 * workload.mib);
    try std.testing.expect(full.step_ns > sl.step_ns);
}

test "144-config sweep orders fastest and slowest and computes headroom minimums" {
    var rows: [matrix.count]Row = undefined;
    try all(.{ .batch_size = 32, .placement = .ospi, .compute = .u55 }, null, &rows);
    const summary = summarize(&rows);
    try std.testing.expect(rows[summary.fastest].result.step_ns < rows[summary.slowest].result.step_ns);
    // 52,683,772 B (50.24 MiB) * 1.25 = 62.80 MiB fits cleanly in 64 MiB OSPI NOR.
    try std.testing.expectEqual(@as(?u64, 64 * workload.mib), summary.flash_min_bytes);
    try std.testing.expectEqual(@as(?u64, 16 * workload.mib), summary.sdram_min_bytes);

    const target = rows[summary.fastest].result.step_ns * 2;
    try all(.{ .batch_size = 32, .placement = .ospi, .compute = .u55 }, target, &rows);
    const judged = summarize(&rows);
    const pick = judged.slowest_meeting.?;
    try std.testing.expect(rows[pick].result.step_ns <= target);
    for (rows) |row| {
        if (row.meets) try std.testing.expect(row.result.step_ns <= rows[pick].result.step_ns);
        if (!row.meets) try std.testing.expect(row.result.step_ns > target);
    }

    // SDRAM placement ranks fastest/slowest by total chapter time (including OSPI->SDRAM copy).
    try all(.{ .batch_size = 32, .placement = .sdram, .compute = .u55 }, null, &rows);
    const sdram_sum = summarize(&rows);
    try std.testing.expect(rows[sdram_sum.fastest].result.page_ns <= rows[matrix.count - 1].result.page_ns);
    try std.testing.expect(rows[sdram_sum.slowest].result.page_ns >= rows[matrix.count - 1].result.page_ns);
}

test "invalid NMT workload parameters are rejected" {
    const ref = matrix.at(matrix.count - 1);
    try std.testing.expectError(error.BadBatch, runOne(.{ .batch_size = 0 }, ref));
    try std.testing.expectError(error.BadLength, runOne(.{ .tgt_len = 0 }, ref));
    try std.testing.expectError(error.BadRate, runOne(.{ .cpu_hz = 0 }, ref));
    try std.testing.expectError(error.BadModel, runOne(.{ .model = .{ .d_model = 0 } }, ref));
    _ = sweep.headroom_percent;
}
