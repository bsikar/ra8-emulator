//! CLI runner and table/JSON reporters for `ra8_emulator sweep --nmt`.
//!
//! Runs the batched Marian ko-en decode workload across batch sizes, weight
//! placement (OSPI flash vs SDRAM), and compute backend (M85 vs Ethos-U55 FC)
//! over the 144-configuration RA8P1 external-memory matrix.
const std = @import("std");

const json = @import("../report/json/json.zig");
const matrix = @import("ra8_board").sizing.matrix;
const nmt = @import("ra8_board").sizing.nmt;
const ra8_board = @import("ra8_board");
const sweep = @import("ra8_board").sizing.sweep;
const sweep_cli = @import("cli.zig");
const sweep_report = @import("report.zig");
const workload = @import("ra8_board").sizing.workload;

/// Reference board profile index in the 144-entry matrix:
/// OSPI x8 @ 166.67 MHz, SDRAM x32 @ 133.00 MHz CL3.
pub const reference_config_index: usize = matrix.count - 1;

pub const BatchSet = union(enum) {
    all,
    one: u16,
};

pub const PlacementSet = enum {
    both,
    ospi,
    sdram,
};

pub const ComputeSet = enum {
    both,
    m85,
    u55,
};

pub const Job = struct {
    part: []const u8 = "ra8p1",
    batches: BatchSet = .all,
    placement: PlacementSet = .both,
    compute: ComputeSet = .both,
    shortlist_per_bubble: u32 = 200,
    all_configs: bool = false,

    pub fn validate(self: Job) error{BadArguments}!void {
        if (!std.mem.eql(u8, self.part, "ra8p1") and !std.mem.eql(u8, self.part, "ra8d2")) {
            return error.BadArguments;
        }
        if (std.mem.eql(u8, self.part, "ra8d2") and self.compute != .m85) {
            return error.BadArguments;
        }
        switch (self.batches) {
            .all => {},
            .one => |b| if (b == 0 or b > 256) return error.BadArguments,
        }
    }

    pub fn scenarioCount(self: Job) usize {
        const nb: usize = if (self.batches == .all) nmt.default_batches.len else 1;
        const np: usize = if (self.placement == .both) 2 else 1;
        const nc: usize = if (self.compute == .both) 2 else 1;
        return nb * np * nc;
    }
};

pub fn emit(out: anytype, job: Job, target_ns: ?u64, as_json: bool) !void {
    try job.validate();
    if (as_json) {
        try writeJson(out, job, target_ns);
    } else {
        try writeTable(out, job, target_ns);
    }
}

fn batchesSlice(job: Job, single: *[1]u16) []const u16 {
    return switch (job.batches) {
        .all => &nmt.default_batches,
        .one => |b| blk: {
            single[0] = b;
            break :blk single[0..1];
        },
    };
}

fn placementsSlice(job: Job) []const nmt.Placement {
    return switch (job.placement) {
        .both => &.{ .ospi, .sdram },
        .ospi => &.{.ospi},
        .sdram => &.{.sdram},
    };
}

fn computesSlice(job: Job) []const nmt.Compute {
    return switch (job.compute) {
        .both => &.{ .m85, .u55 },
        .m85 => &.{.m85},
        .u55 => &.{.u55},
    };
}

fn makeSpec(job: Job, batch: u16, placement: nmt.Placement, compute: nmt.Compute) nmt.Spec {
    return .{
        .batch_size = batch,
        .placement = placement,
        .compute = compute,
        .shortlist_per_bubble = job.shortlist_per_bubble,
    };
}

fn writeTable(out: anytype, job: Job, target_ns: ?u64) !void {
    const model: nmt.Model = .{};
    try out.print(
        "nmt decode sizing sweep: part {s}, ko-en (d={d} ff={d} dec={d} vocab={d} shortlist={d}), " ++
            "{d} scenario(s) x {d} configs\n",
        .{
            job.part,
            model.d_model,
            model.d_ff,
            model.num_dec_layers,
            model.vocab_size,
            job.shortlist_per_bubble,
            job.scenarioCount(),
            matrix.count,
        },
    );
    try out.writeAll(
        "reference #143: OSPI x8 166.67 MHz, SDRAM x32 133.00 MHz CL3 " ++
            "(fast #71: CL2; slow #72: OSPI x1 41.67 / SDRAM x8 66.50 CL3)\n",
    );
    try out.writeAll(
        "batch  place  comp  wt B/step  fl/sd min    " ++
            "ref step ms (npu/cpu/stl)   ref s/pg  ref s/ch   fast s/pg  slow s/pg\n",
    );

    var single: [1]u16 = undefined;
    var rows: [matrix.count]nmt.Row = undefined;
    for (batchesSlice(job, &single)) |batch| {
        try writeBatchTable(out, job, batch, target_ns, &rows);
    }
    try out.print("note: {s}\n", .{sweep_report.caveat});
}

fn writeBatchTable(
    out: anytype,
    job: Job,
    batch: u16,
    target_ns: ?u64,
    rows: *[matrix.count]nmt.Row,
) !void {
    for (placementsSlice(job)) |placement| {
        for (computesSlice(job)) |compute| {
            const spec = makeSpec(job, batch, placement, compute);
            try nmt.all(spec, target_ns, rows);
            try writeSummaryRow(out, spec, rows);
            if (job.all_configs) try writeConfigTable(out, spec, target_ns, rows);
        }
    }
}

fn writeSummaryRow(out: anytype, spec: nmt.Spec, rows: []const nmt.Row) !void {
    const summary = nmt.summarize(rows);
    const ref = rows[reference_config_index].result;
    const fast = rows[summary.fastest].result;
    const slow = rows[summary.slowest].result;
    try out.print("{d:>5}  {s:<5}  {s:<4}  {d:>9}  ", .{
        spec.batch_size,
        @tagName(spec.placement),
        @tagName(spec.compute),
        ref.weight_bytes_per_step,
    });
    try sizeShort(out, summary.flash_min_bytes);
    try out.writeByte('/');
    try sizeShort(out, summary.sdram_min_bytes);
    try out.writeAll("  ");
    try millis(out, ref.step_ns);
    try out.writeAll(" (");
    try millisCompact(out, ref.npu_ns);
    try out.writeByte('/');
    try millisCompact(out, ref.cpu_ns);
    try out.writeByte('/');
    try millisCompact(out, ref.stall_ns);
    try out.writeAll(")  ");
    try seconds(out, ref.page_ns);
    try out.writeAll("  ");
    try seconds(out, ref.chapter_ns);
    try out.writeAll("   ");
    try seconds(out, fast.page_ns);
    try out.writeAll("  ");
    try seconds(out, slow.page_ns);
    try out.writeByte('\n');
}

fn writeConfigTable(out: anytype, spec: nmt.Spec, target_ns: ?u64, rows: []const nmt.Row) !void {
    try out.print("  configs for batch={d} placement={s} compute={s} (copy_to_sdram=", .{
        spec.batch_size,
        @tagName(spec.placement),
        @tagName(spec.compute),
    });
    try millisCompact(out, rows[reference_config_index].result.copy_to_sdram_ns);
    try out.writeAll(" ms at #143):\n");
    try out.writeAll("   #  ospi          sdram             step ms    s/page    s/chap  target\n");
    for (rows, 0..) |row, index| {
        try out.print("{d:>4}  x{d} ", .{ index, row.config.ospi.width });
        try mhz(out, row.config.ospi.clock_hz);
        try out.print("  x{d:<2} ", .{row.config.sdram.width});
        try mhz(out, row.config.sdram.clock_hz);
        try out.print(" CL{d}  ", .{row.config.sdram.latency_cycles});
        try millis(out, row.result.step_ns);
        try out.writeAll("  ");
        try seconds(out, row.result.page_ns);
        try out.writeAll("  ");
        try seconds(out, row.result.chapter_ns);
        const verdict = if (target_ns == null) "-" else if (row.meets) "meets" else "misses";
        try out.print("  {s}\n", .{verdict});
    }
}

fn writeJson(out: anytype, job: Job, target_ns: ?u64) !void {
    const model: nmt.Model = .{};
    var j = json.over(out);
    try j.open(null, '{');
    try j.field("report", "nmt_decode_sizing");
    try j.field("part", job.part);
    try j.field("caveat", sweep_report.caveat);
    try j.field("target_ns", target_ns);
    try j.open("model", '{');
    try j.field("name", "ko-en");
    try j.field("d_model", model.d_model);
    try j.field("d_ff", model.d_ff);
    try j.field("num_enc_layers", model.num_enc_layers);
    try j.field("num_dec_layers", model.num_dec_layers);
    try j.field("vocab_size", model.vocab_size);
    try j.field("model_bytes", model.model_bytes);
    try j.field("shortlist_per_bubble", job.shortlist_per_bubble);
    try j.close('}');
    try j.open("scenarios", '[');
    var single: [1]u16 = undefined;
    var rows: [matrix.count]nmt.Row = undefined;
    for (batchesSlice(job, &single)) |batch| {
        for (placementsSlice(job)) |placement| {
            for (computesSlice(job)) |compute| {
                const spec = makeSpec(job, batch, placement, compute);
                try nmt.all(spec, target_ns, &rows);
                try writeScenarioJson(&j, spec, job.all_configs, target_ns, &rows);
            }
        }
    }
    try j.close(']');
    try j.close('}');
    try out.writeByte('\n');
}

fn writeScenarioJson(j: anytype, spec: nmt.Spec, all_configs: bool, target_ns: ?u64, rows: []const nmt.Row) !void {
    const summary = nmt.summarize(rows);
    const ref = rows[reference_config_index].result;
    try j.open(null, '{');
    try j.field("batch_size", spec.batch_size);
    try j.field("placement", @tagName(spec.placement));
    try j.field("compute", @tagName(spec.compute));
    try j.field("lm_head_rows", ref.lm_head_rows);
    try j.field("weight_bytes_per_step", ref.weight_bytes_per_step);
    try j.field("sdram_bytes_per_step", ref.sdram_bytes_per_step);
    try j.field("flash_high_water_bytes", ref.flash_high_bytes);
    try j.field("sdram_high_water_bytes", ref.sdram_high_bytes);
    try j.field("headroom_percent", sweep.headroom_percent);
    try j.field("flash_min_bytes", summary.flash_min_bytes);
    try j.field("sdram_min_bytes", summary.sdram_min_bytes);
    try j.field("fastest_config", summary.fastest);
    try j.field("reference_config", reference_config_index);
    try j.field("slowest_config", summary.slowest);
    try j.field("slowest_config_meeting_target", if (target_ns == null) null else summary.slowest_meeting);
    try writeMetricsJson(j, "reference", ref);
    try writeMetricsJson(j, "fastest", rows[summary.fastest].result);
    try writeMetricsJson(j, "slowest", rows[summary.slowest].result);
    if (all_configs) {
        try j.open("configs", '[');
        for (rows, 0..) |row, index| {
            try writeConfigJson(j, index, row);
        }
        try j.close(']');
    }
    try j.close('}');
}

fn writeMetricsJson(j: anytype, name: []const u8, r: nmt.StepResult) !void {
    try j.open(name, '{');
    try j.field("step_ns", r.step_ns);
    try j.field("npu_ns", r.npu_ns);
    try j.field("cpu_ns", r.cpu_ns);
    try j.field("stall_ns", r.stall_ns);
    try j.field("copy_to_sdram_ns", r.copy_to_sdram_ns);
    try j.field("page_ns", r.page_ns);
    try j.field("chapter_ns", r.chapter_ns);
    try j.close('}');
}

fn writeConfigJson(j: anytype, index: usize, row: nmt.Row) !void {
    try j.open(null, '{');
    try j.field("index", index);
    try j.field("ospi_width_bits", row.config.ospi.width);
    try j.field("ospi_clock_hz", row.config.ospi.clock_hz);
    try j.field("sdram_width_bits", row.config.sdram.width);
    try j.field("sdram_clock_hz", row.config.sdram.clock_hz);
    try j.field("sdram_cas_latency", row.config.sdram.latency_cycles);
    try j.field("step_ns", row.result.step_ns);
    try j.field("page_ns", row.result.page_ns);
    try j.field("chapter_ns", row.result.chapter_ns);
    try j.field("meets_target", row.meets);
    try j.close('}');
}

fn sizeShort(out: anytype, bytes: ?u64) !void {
    if (bytes) |value| return out.print("{d:>3}M", .{value / workload.mib});
    try out.writeAll(" >mx");
}

fn mhz(out: anytype, hz: u32) !void {
    try out.print("{d:>3}.{d:0>2} MHz", .{ hz / 1_000_000, hz / 10_000 % 100 });
}

fn millis(out: anytype, ns: u64) !void {
    try out.print("{d:>6}.{d:0>3}", .{ ns / 1_000_000, ns / 1_000 % 1_000 });
}

fn millisCompact(out: anytype, ns: u64) !void {
    try out.print("{d}.{d:0>1}", .{ ns / 1_000_000, ns / 100_000 % 10 });
}

fn seconds(out: anytype, ns: u64) !void {
    try out.print("{d:>4}.{d:0>3}s", .{ ns / 1_000_000_000, ns / 1_000_000 % 1_000 });
}

test "sweep --nmt defaults to ra8p1 with all 16 batch x placement x compute scenarios" {
    const options = try sweep_cli.parse(&[_][]const u8{"--nmt"});
    const job = options.nmt.?;
    try std.testing.expectEqualStrings("ra8p1", job.part);
    try std.testing.expectEqual(@as(usize, 16), job.scenarioCount());
    try std.testing.expect(!options.json);
    try std.testing.expect(!job.all_configs);
}

test "sweep --nmt parses explicit filters and rejects invalid combinations" {
    const options = try sweep_cli.parse(&[_][]const u8{
        "--nmt",       "--part",   "ra8p1",     "--batch",     "32",
        "--placement", "sdram",    "--compute", "u55",         "--shortlist",
        "0",           "--config", "all",       "--target-ms", "150",
        "--report",    "json",
    });
    const job = options.nmt.?;
    try std.testing.expectEqual(@as(usize, 1), job.scenarioCount());
    try std.testing.expectEqual(@as(u32, 0), job.shortlist_per_bubble);
    try std.testing.expect(job.all_configs);
    try std.testing.expect(options.json);
    try std.testing.expectEqual(@as(?u64, 150_000_000), options.target_ns);

    // ra8d2 lacks Ethos-U55 so --compute both or u55 is refused, while m85 is accepted.
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8d2" }));
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{
        "--nmt",
        "--part",
        "ra8d2",
        "--compute",
        "u55",
    }));
    const d2 = try sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8d2", "--compute", "m85" });
    try std.testing.expectEqualStrings("ra8d2", d2.nmt.?.part);

    // Mixing --nmt with --elf or synthetic flags is refused.
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--weights-mib", "8" }));
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{
        "--nmt",
        "--elf",
        "a.elf",
        "--ms",
        "1",
    }));
    try std.testing.expectError(error.BadArguments, sweep_cli.parse(&[_][]const u8{ "--nmt", "--batch", "0" }));
}

test "sweep --nmt JSON output parses cleanly for all 16 scenarios and all 144 configs" {
    const options = try sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8p1", "--report", "json" });
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try emit(&buffer.writer, options.nmt.?, options.target_ns, true);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buffer.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("nmt_decode_sizing", root.get("report").?.string);
    try std.testing.expectEqualStrings("ra8p1", root.get("part").?.string);
    try std.testing.expectEqual(@as(usize, 16), root.get("scenarios").?.array.items.len);

    // Also verify --config all emits all 144 memory configs per scenario.
    const single = try sweep_cli.parse(&[_][]const u8{
        "--nmt", "--batch", "32", "--placement", "sdram", "--compute", "u55", "--config", "all", "--report", "json",
    });
    var full_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer full_buf.deinit();
    try emit(&full_buf.writer, single.nmt.?, single.target_ns, true);
    const full_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, full_buf.written(), .{});
    defer full_parsed.deinit();
    const scenario = full_parsed.value.object.get("scenarios").?.array.items[0].object;
    try std.testing.expectEqual(@as(usize, matrix.count), scenario.get("configs").?.array.items.len);
}

test "sweep --nmt table output lists all 16 scenarios with header and caveat" {
    const options = try sweep_cli.parse(&[_][]const u8{ "--nmt", "--part", "ra8p1" });
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try emit(&buffer.writer, options.nmt.?, options.target_ns, false);
    const text = buffer.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "nmt decode sizing sweep: part ra8p1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "16 scenario(s) x 144 configs") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "   64  sdram  u55 ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "note: sizes and byte counts are exact") != null);
}
