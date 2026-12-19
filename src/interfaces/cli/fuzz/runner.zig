//! Multi-core coordinator, live stats reporter, and `--smoke` CI entrypoint
//! for `ra8_emulator fuzz` (RA8EMU-1442, RA8EMU-1443).
const std = @import("std");

const args_mod = @import("args.zig");
const cow_adapter = @import("cow_adapter.zig");
const elf = @import("ra8_board").image.elf;
const fuzz = @import("ra8_session").fuzz;
const io_store = @import("io_store.zig");
const symbols = @import("ra8_session").symbols;

pub const CampaignSummary = struct {
    jobs: usize,
    executions: u64,
    elapsed_ms: u64,
    execs_per_sec: f64,
    edges_covered: usize,
    density_pct: f64,
    corpus_size: usize,
    total_crashes: u64,
    unique_crashes: usize,
    cow_restores: u64,
    cow_pages_restored: u64,
};

const Coordinator = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    virgin_bits: [fuzz.coverage.map_size]u8 = @splat(0xFF),
    dedup: fuzz.triage.Deduplicator,
    corpus_dir: ?[]const u8,
    crashes_dir: ?[]const u8,
    start_ns: i96,
    last_report_ns: i96,
    target_iters: u64,
    total_execs: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    corpus_saved: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    io_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    quiet: bool = false,

    fn init(allocator: std.mem.Allocator, io: std.Io, opts: args_mod.Options, quiet: bool) Coordinator {
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        return .{
            .allocator = allocator,
            .io = io,
            .dedup = fuzz.triage.Deduplicator.init(allocator),
            .corpus_dir = opts.corpus_dir,
            .crashes_dir = opts.crashes_dir,
            .start_ns = now,
            .last_report_ns = now,
            .target_iters = opts.resolvedIterations(),
            .quiet = quiet,
        };
    }

    fn deinit(self: *Coordinator) void {
        self.dedup.deinit();
    }

    fn noteIoError(self: *Coordinator, label: []const u8, err: anyerror) void {
        _ = self.io_errors.fetchAdd(1, .monotonic);
        if (!self.quiet) std.debug.print("[fuzz] {s} save failed: {s}\n", .{ label, @errorName(err) });
    }

    fn shouldStop(ctx: *anyopaque) bool {
        const self: *Coordinator = @ptrCast(@alignCast(ctx));
        return self.stop_flag.load(.monotonic);
    }

    fn onNewCorpus(ctx: *anyopaque, data: []const u8, _: usize) void {
        const self: *Coordinator = @ptrCast(@alignCast(ctx));
        const seq = self.corpus_saved.fetchAdd(1, .monotonic) + 1;
        if (self.corpus_dir) |dir| {
            io_store.saveCorpusEntry(self.io, dir, seq, data) catch |err| self.noteIoError("corpus", err);
        }
    }

    fn onCrash(ctx: *anyopaque, crash: *const fuzz.engine.CrashArtifact) void {
        const self: *Coordinator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const execs = self.total_execs.load(.monotonic);
        const rec = self.dedup.record(&crash.info, crash.minimized_input.len, execs) catch return;
        if (rec.outcome == .duplicate) return;

        if (self.crashes_dir) |dir| {
            io_store.saveCrashArtifact(self.io, dir, crash) catch |err| self.noteIoError("crash", err);
        }
        if (!self.quiet) {
            std.debug.print(
                "[fuzz] crash {s} sig={x:0>16} pc=0x{x:0>8} len={d}\n",
                .{ crash.info.kind.name(), crash.signature, crash.info.pc, crash.minimized_input.len },
            );
        }
    }

    fn syncBitmap(ctx: *anyopaque, worker_virgin: *[fuzz.coverage.map_size]u8) void {
        const self: *Coordinator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const word_count = fuzz.coverage.map_size / 8;
        const g: *align(1) [word_count]u64 = std.mem.bytesAsValue([word_count]u64, &self.virgin_bits);
        const w: *align(1) [word_count]u64 = std.mem.bytesAsValue([word_count]u64, worker_virgin);
        for (0..word_count) |i| {
            const merged = g[i] & w[i];
            g[i] = merged;
            w[i] = merged;
        }
    }

    fn onProgress(ctx: *anyopaque, _: fuzz.engine.Progress) void {
        const self: *Coordinator = @ptrCast(@alignCast(ctx));
        const execs = self.total_execs.fetchAdd(64, .monotonic) + 64;
        if (self.quiet) return;

        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (now - self.last_report_ns < 500_000_000) return;
        self.last_report_ns = now;

        const elapsed_ns = @max(now - self.start_ns, 1);
        const rate = (@as(f64, @floatFromInt(execs)) * 1e9) / @as(f64, @floatFromInt(elapsed_ns));
        const edges = countEdges(&self.virgin_bits);
        const pct = (@as(f64, @floatFromInt(edges)) * 100.0) / @as(f64, @floatFromInt(fuzz.coverage.map_size));
        std.debug.print(
            "[fuzz] execs={d} rate={d:.0}/s edges={d}/{d} ({d:.2}%) crashes={d}\n",
            .{ execs, rate, edges, fuzz.coverage.map_size, pct, self.dedup.uniqueCount() },
        );
    }

    fn callbacks(self: *Coordinator) fuzz.engine.Callbacks {
        return .{
            .context = self,
            .onNewCorpusFn = onNewCorpus,
            .onCrashFn = onCrash,
            .shouldStopFn = shouldStop,
            .onProgressFn = onProgress,
            .syncBitmapFn = syncBitmap,
        };
    }
};

const WorkerJob = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    elf_bytes: []const u8,
    cfg: fuzz.engine.Config,
    dict_text: ?[]const u8,
    seeds: []const []const u8,
    coord: *Coordinator,
    result: fuzz.engine.RunSummary = .{},
    err: ?anyerror = null,

    fn run(self: *WorkerJob) void {
        self.runInner() catch |e| {
            self.err = e;
        };
    }

    fn runInner(self: *WorkerJob) !void {
        var adapter = cow_adapter.Adapter.init(self.allocator);
        defer adapter.deinit();

        var eng = try fuzz.engine.Engine.init(
            self.allocator,
            self.io,
            self.elf_bytes,
            self.cfg,
            adapter.backend(),
            self.dict_text,
            self.seeds,
        );
        defer eng.deinit();

        self.result = try eng.run(self.coord.callbacks());
        Coordinator.syncBitmap(self.coord, &eng.bitmap.virgin_bits);
    }
};

/// Main CLI entrypoint for `ra8_emulator fuzz ...`.
pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    const opts = args_mod.parse(argv) catch |err| switch (err) {
        error.HelpRequested => {
            std.debug.print("{s}", .{args_mod.usage});
            return 0;
        },
        else => {
            std.debug.print("fuzz: {s}\n{s}", .{ @errorName(err), args_mod.usage });
            return 2;
        },
    };

    const summary = execute(allocator, io, opts, false) catch |err| {
        std.debug.print("fuzz: {s}\n", .{@errorName(err)});
        return 1;
    };
    printSummary(opts, summary);

    // Built-in `--smoke` self-test expects to discover the seeded bug (>0 crashes).
    if (opts.smoke and opts.elf_path == null) {
        return if (summary.unique_crashes > 0 and summary.edges_covered >= 4) 0 else 1;
    }
    // Real-firmware `--smoke` fails CI if a regression crash is found.
    if (opts.smoke and summary.unique_crashes > 0) return 1;
    return 0;
}

/// Execute a fuzzing campaign and return aggregated multi-worker statistics.
pub fn execute(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: args_mod.Options,
    quiet: bool,
) !CampaignSummary {
    const builtin_smoke = opts.smoke and opts.elf_path == null;
    const elf_bytes = if (opts.elf_path) |path|
        try io_store.readFile(allocator, io, path, io_store.max_elf_bytes)
    else
        try fuzz.smoke.buildElf(allocator);
    defer allocator.free(elf_bytes);

    const img = try elf.Image.init(elf_bytes);
    const trigger_pc = try resolveOptPlace(img, opts.trigger_place, builtin_smoke, fuzz.smoke.trigger_pc);
    const stop_pc = try resolveOptPlace(img, opts.stop_place, builtin_smoke, fuzz.smoke.stop_pc);
    const dict_text = try readOptDict(allocator, io, opts.dict_path);
    defer if (dict_text) |d| allocator.free(d);

    var seed_list: io_store.SeedList = if (opts.corpus_dir) |dir|
        try io_store.loadCorpusDir(allocator, io, dir)
    else
        .{ .allocator = allocator };
    defer seed_list.deinit();
    const seed_slices = try seed_list.slices(allocator);
    defer allocator.free(seed_slices);

    var coord = Coordinator.init(allocator, io, opts, quiet);
    defer coord.deinit();

    const jobs = try buildJobs(allocator, io, opts, elf_bytes, trigger_pc, stop_pc, dict_text, seed_slices, &coord);
    defer allocator.free(jobs);
    try runWorkers(allocator, jobs);
    return summarizeCampaign(io, jobs, &coord);
}

fn buildJobs(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: args_mod.Options,
    elf_bytes: []const u8,
    trigger_pc: ?u32,
    stop_pc: ?u32,
    dict_text: ?[]const u8,
    seeds: []const []const u8,
    coord: *Coordinator,
) ![]WorkerJob {
    const jobs_count = @max(opts.jobs, 1);
    const jobs = try allocator.alloc(WorkerJob, jobs_count);
    const total_iters = opts.resolvedIterations();
    const per_worker = if (total_iters == 0) 0 else (total_iters + jobs_count - 1) / jobs_count;
    for (jobs, 0..) |*job, i| {
        job.* = .{
            .allocator = allocator,
            .io = io,
            .elf_bytes = elf_bytes,
            .cfg = .{
                .device = opts.device,
                .machine = opts.machine,
                .target = opts.target,
                .trigger_pc = trigger_pc,
                .stop_pc = stop_pc,
                .max_instructions = opts.resolvedMaxInstructions(),
                .max_iterations = per_worker,
                .max_input_len = opts.max_input_len,
                .seed = opts.seed +% (@as(u64, i) *% 0x9E37_79B9_7F4A_7C15),
                .structure = opts.structure,
                .oracle = .{
                    .sp_min = opts.sp_min,
                    .detect_hang = opts.detect_hang,
                    .treat_bkpt_as_crash = opts.treat_bkpt_as_crash,
                },
                .minimize_crashes = opts.minimize_crashes,
                .full_periph_restore = opts.full_periph_restore,
            },
            .dict_text = dict_text,
            .seeds = seeds,
            .coord = coord,
        };
    }
    return jobs;
}

fn runWorkers(allocator: std.mem.Allocator, jobs: []WorkerJob) !void {
    if (jobs.len == 1) {
        jobs[0].run();
        return;
    }
    const threads = try allocator.alloc(std.Thread, jobs.len);
    defer allocator.free(threads);
    var spawned: usize = 0;
    errdefer for (threads[0..spawned]) |t| {
        t.join();
    };
    for (jobs, 0..) |*job, i| {
        threads[i] = try std.Thread.spawn(.{}, WorkerJob.run, .{job});
        spawned += 1;
    }
    for (threads) |t| {
        t.join();
    }
}

fn summarizeCampaign(io: std.Io, jobs: []const WorkerJob, coord: *const Coordinator) !CampaignSummary {
    var total_execs: u64 = 0;
    var corpus_max: usize = 0;
    var cow_restores: u64 = 0;
    var cow_pages: u64 = 0;
    for (jobs) |job| {
        if (job.err) |e| return e;
        total_execs += job.result.executions;
        corpus_max = @max(corpus_max, job.result.corpus_size);
        cow_restores += job.result.cow_restores;
        cow_pages += job.result.cow_pages_restored;
    }
    const elapsed_ns = @max(std.Io.Clock.awake.now(io).nanoseconds - coord.start_ns, 1);
    const edges = countEdges(&coord.virgin_bits);
    return .{
        .jobs = jobs.len,
        .executions = total_execs,
        .elapsed_ms = @intCast(@divTrunc(elapsed_ns, 1_000_000)),
        .execs_per_sec = (@as(f64, @floatFromInt(total_execs)) * 1e9) / @as(f64, @floatFromInt(elapsed_ns)),
        .edges_covered = edges,
        .density_pct = (@as(f64, @floatFromInt(edges)) * 100.0) / @as(f64, @floatFromInt(fuzz.coverage.map_size)),
        .corpus_size = corpus_max,
        .total_crashes = coord.dedup.total_crashes,
        .unique_crashes = coord.dedup.uniqueCount(),
        .cow_restores = cow_restores,
        .cow_pages_restored = cow_pages,
    };
}

fn resolveOptPlace(image: elf.Image, place: ?[]const u8, use_default: bool, default_pc: u32) !?u32 {
    if (place) |pl| return try resolvePlace(image, pl);
    return if (use_default) default_pc else null;
}

fn readOptDict(allocator: std.mem.Allocator, io: std.Io, path: ?[]const u8) !?[]u8 {
    const p = path orelse return null;
    return try io_store.readFile(allocator, io, p, io_store.max_dict_bytes);
}

fn resolvePlace(image: elf.Image, place: []const u8) !u32 {
    if (std.fmt.parseInt(u32, place, 0)) |addr| {
        return addr;
    } else |parse_err| {
        if (place.len == 0) return parse_err;
        return symbols.addressOf(image, place) orelse error.UnknownSymbol;
    }
}

fn countEdges(virgin: *const [fuzz.coverage.map_size]u8) usize {
    var count: usize = 0;
    for (virgin) |v| {
        if (v != 0xFF) count += 1;
    }
    return count;
}

fn printSummary(opts: args_mod.Options, s: CampaignSummary) void {
    if (opts.json) {
        std.debug.print(
            "{{\"jobs\":{d},\"executions\":{d},\"elapsed_ms\":{d},\"execs_per_sec\":{d:.1}," ++
                "\"edges_covered\":{d},\"density_pct\":{d:.3},\"corpus_size\":{d}," ++
                "\"total_crashes\":{d},\"unique_crashes\":{d},\"cow_restores\":{d}," ++
                "\"cow_pages_restored\":{d}}}\n",
            .{
                s.jobs,           s.executions,   s.elapsed_ms,         s.execs_per_sec,
                s.edges_covered,  s.density_pct,  s.corpus_size,        s.total_crashes,
                s.unique_crashes, s.cow_restores, s.cow_pages_restored,
            },
        );
        return;
    }
    std.debug.print(
        "fuzz summary: jobs={d} execs={d} rate={d:.0}/s edges={d}/65536 ({d:.2}%) " ++
            "corpus={d} unique_crashes={d} total_crashes={d} cow_restores={d} cow_pages={d}\n",
        .{
            s.jobs,         s.executions,         s.execs_per_sec,  s.edges_covered,
            s.density_pct,  s.corpus_size,        s.unique_crashes, s.total_crashes,
            s.cow_restores, s.cow_pages_restored,
        },
    );
}

// --- tests ---

test "multi-core fuzz smoke runs across 2 worker threads using CowSnapshot and writes .ra8trace" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var crash_dir_buf: [256]u8 = undefined;
    const crash_dir = try std.fmt.bufPrint(&crash_dir_buf, ".zig-cache/tmp/{s}/crashes", .{tmp.sub_path});
    var corpus_dir_buf: [256]u8 = undefined;
    const corpus_dir = try std.fmt.bufPrint(&corpus_dir_buf, ".zig-cache/tmp/{s}/corpus", .{tmp.sub_path});

    const summary = try execute(allocator, io, .{
        .smoke = true,
        .jobs = 2,
        .iterations = 2000,
        .corpus_dir = corpus_dir,
        .crashes_dir = crash_dir,
        .seed = 0xC15A_04E1,
    }, true);

    try std.testing.expectEqual(@as(usize, 2), summary.jobs);
    try std.testing.expectEqual(@as(u64, 2000), summary.executions);
    try std.testing.expect(summary.unique_crashes >= 1);
    try std.testing.expect(summary.edges_covered >= 4);
    try std.testing.expect(summary.cow_restores >= 2000);
    try std.testing.expect(summary.execs_per_sec > 1000.0);
}
