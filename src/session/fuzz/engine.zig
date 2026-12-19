//! Coverage-guided snapshot-reset firmware fuzzing engine
//! (RA8EMU-1435..1441, RA8EMU-1443).
//!
//! Pure in-memory session component (ADR 0004 D20: zero host file I/O). Boots
//! a target ELF inside an isolated `Harness`, captures a dirty-page CoW
//! snapshot at `trigger_pc`, runs coverage-guided mutations with AFL 64 KiB
//! edge feedback, detects architectural faults/oracles, deduplicates and
//! minimizes crashes, and emits `.ra8trace` reproducer bytes via callbacks.
const std = @import("std");

const corpus_mod = @import("corpus.zig");
const coverage = @import("coverage.zig");
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const harness_mod = @import("../harness/harness.zig");
const inject = @import("inject.zig");
const mutator_mod = @import("mutator.zig");
const oracle = @import("oracle.zig");
const smoke = @import("smoke.zig");
const snapshot_mod = @import("snapshot.zig");
const trace = @import("trace.zig");
const triage = @import("triage.zig");
const types = @import("types.zig");

pub const Config = types.Config;
pub const CrashArtifact = types.CrashArtifact;
pub const Progress = types.Progress;
pub const Callbacks = types.Callbacks;
pub const ExecResult = types.ExecResult;
pub const RunSummary = types.RunSummary;

const StepOutcome = struct { steps: u64, stop: ?cpu_mod.Stop, reached_stop: bool };

/// Single-worker coverage-guided snapshot-reset fuzzer engine.
pub const Engine = struct {
    allocator: std.mem.Allocator,
    cfg: Config,
    harness: *harness_mod.Harness,
    snapshot: *snapshot_mod.GuestSnapshot,
    bitmap: *coverage.EdgeBitmap,
    mutator: mutator_mod.Mutator,
    corpus: corpus_mod.Corpus,
    dedup: triage.Deduplicator,
    baseline: oracle.Baseline = .{},
    elf_digest: [32]u8,
    executions: u64 = 0,
    last_crash_kind: ?oracle.CrashKind = null,
    needs_periph_tick: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        elf_bytes: []const u8,
        cfg: Config,
        cow_backend: ?snapshot_mod.CowBackend,
        dict_text: ?[]const u8,
        seeds: []const []const u8,
    ) !Engine {
        const harness = try allocator.create(harness_mod.Harness);
        errdefer allocator.destroy(harness);
        harness.* = try harness_mod.open(allocator, io, .{
            .elf_bytes = elf_bytes,
            .device = cfg.device,
            .machine = cfg.machine,
            .bus_errors = cfg.bus_errors,
            .idle_skip = false,
            .files = null,
        });
        errdefer harness.deinit();

        const periph_target = cfg.target != .ram;
        const snap = try allocator.create(snapshot_mod.GuestSnapshot);
        errdefer allocator.destroy(snap);
        const full_snap = cfg.full_periph_restore or periph_target;
        snap.* = snapshot_mod.GuestSnapshot.init(allocator, harness, cow_backend, full_snap);
        errdefer snap.deinit();

        const bmp = try allocator.create(coverage.EdgeBitmap);
        errdefer allocator.destroy(bmp);
        bmp.* = coverage.EdgeBitmap.init();

        var mut = mutator_mod.Mutator.init(cfg.seed, cfg.max_input_len, cfg.structure);
        if (dict_text) |txt| _ = mut.dict.parseAflText(txt);

        var corpus = try initCorpus(allocator, seeds);
        errdefer corpus.deinit();

        var engine: Engine = .{
            .allocator = allocator,
            .cfg = cfg,
            .harness = harness,
            .snapshot = snap,
            .bitmap = bmp,
            .mutator = mut,
            .corpus = corpus,
            .dedup = triage.Deduplicator.init(allocator),
            .elf_digest = trace.digestElf(elf_bytes),
            .needs_periph_tick = periph_target,
        };
        errdefer engine.dedup.deinit();

        try engine.bootToTrigger();
        try engine.snapshot.capture();
        const store = harness.session().store() orelse return error.NoStore;
        engine.baseline = oracle.captureBaseline(harness.primaryCpu(), store, harness.board());
        return engine;
    }

    pub fn deinit(self: *Engine) void {
        self.dedup.deinit();
        self.corpus.deinit();
        self.allocator.destroy(self.bitmap);
        self.snapshot.deinit();
        self.allocator.destroy(self.snapshot);
        self.harness.deinit();
        self.allocator.destroy(self.harness);
        self.* = undefined;
    }

    /// Execute one mutated input from the golden CoW snapshot.
    pub fn runOne(self: *Engine, input: []const u8) !ExecResult {
        _ = try self.snapshot.restore();
        const cpu = self.harness.primaryCpu();
        const board = self.harness.board();
        const store = self.harness.session().store() orelse return error.NoStore;
        _ = try inject.apply(self.cfg.target, cpu, store, board, input);

        self.bitmap.resetRun();
        const prev_listener = cpu.retire_listener;
        cpu.retire_listener = self.bitmap.retireListener();
        defer cpu.retire_listener = prev_listener;

        const out = try self.stepLoop(cpu, board);
        const exhausted = !out.reached_stop and out.stop == null and out.steps >= self.cfg.max_instructions;
        const crash = oracle.inspect(self.cfg.oracle, self.baseline, cpu, store, board, out.stop, out.steps, exhausted);
        return .{ .instructions = out.steps, .crash = crash, .new_cov = self.bitmap.hasNewBits() };
    }

    fn stepLoop(self: *Engine, cpu: *cpu_mod.Cpu, board: anytype) !StepOutcome {
        var steps: u64 = 0;
        while (steps < self.cfg.max_instructions) {
            if (reachedStopPc(self.cfg.stop_pc, cpu.regs.pc)) {
                return .{ .steps = steps, .stop = null, .reached_stop = true };
            }
            if (cpu.step()) |s| {
                return .{ .steps = steps, .stop = s, .reached_stop = false };
            }
            steps += 1;
            if (self.needs_periph_tick and (steps & 63) == 0) try board.tick(self.harness.guest(), 64);
            if (inFaultHandler(cpu)) break;
        }
        return .{ .steps = steps, .stop = null, .reached_stop = false };
    }

    /// Run the coverage-guided fuzzing loop until `max_iterations` or `shouldStop`.
    pub fn run(self: *Engine, callbacks: Callbacks) !RunSummary {
        const scratch = try self.allocator.alloc(u8, @max(self.cfg.max_input_len, 1));
        defer self.allocator.free(scratch);

        try self.runSeedCorpus(callbacks);
        while (!self.limitReached(callbacks)) {
            const entry = self.corpus.selectNext(self.mutator.rng()) orelse break;
            try self.fuzzEntry(entry, scratch, callbacks);
        }
        return self.summary();
    }

    fn limitReached(self: *const Engine, callbacks: Callbacks) bool {
        if (callbacks.shouldStop()) return true;
        return self.cfg.max_iterations > 0 and self.executions >= self.cfg.max_iterations;
    }

    fn runSeedCorpus(self: *Engine, callbacks: Callbacks) !void {
        for (0..self.corpus.count()) |i| {
            if (callbacks.shouldStop()) break;
            const seed = self.corpus.get(i).data;
            const res = try self.runOne(seed);
            self.executions += 1;
            if (res.crash) |c| try self.handleCrash(c, seed, callbacks);
        }
    }

    fn fuzzEntry(self: *Engine, entry: *const corpus_mod.Entry, scratch: []u8, callbacks: Callbacks) !void {
        const energy = self.corpus.energyFor(entry);
        const seed_copy = try self.allocator.dupe(u8, entry.data);
        defer self.allocator.free(seed_copy);
        const entry_id = entry.id;
        const entry_depth = entry.depth;

        var e: u32 = 0;
        while (e < energy and !self.limitReached(callbacks)) : (e += 1) {
            const partner = self.corpus.pickSplicePartner(self.mutator.rng(), entry_id);
            const mutated = self.mutator.mutate(seed_copy, partner, scratch);
            const res = try self.runOne(mutated);
            self.executions += 1;
            try self.recordOutcome(mutated, entry_depth, res, callbacks);
        }
    }

    fn recordOutcome(self: *Engine, mutated: []const u8, depth: u32, res: ExecResult, callbacks: Callbacks) !void {
        if (res.new_cov != .none) {
            const edges = self.bitmap.coveredEdges();
            const added = try self.corpus.add(mutated, .{
                .edges_found = @intCast(@min(edges, std.math.maxInt(u32))),
                .depth = depth + 1,
                .favored = res.new_cov == .new_edge,
            });
            if (added != null) callbacks.onNewCorpus(mutated, edges);
        }
        if (res.crash) |c| try self.handleCrash(c, mutated, callbacks);
        if ((self.executions & 63) == 0) {
            callbacks.syncBitmap(&self.bitmap.virgin_bits);
            callbacks.onProgress(.{
                .executions = self.executions,
                .edges_covered = self.bitmap.coveredEdges(),
                .corpus_size = self.corpus.count(),
                .unique_crashes = self.dedup.uniqueCount(),
            });
        }
    }

    pub fn summary(self: *const Engine) RunSummary {
        const snap_stats = self.snapshot.stats();
        return .{
            .executions = self.executions,
            .edges_covered = self.bitmap.coveredEdges(),
            .corpus_size = self.corpus.count(),
            .total_crashes = self.dedup.total_crashes,
            .unique_crashes = self.dedup.uniqueCount(),
            .cow_restores = snap_stats.restores,
            .cow_pages_restored = snap_stats.pages_restored,
            .cow_cached_pages = snap_stats.cached_pages,
            .last_crash_kind = self.last_crash_kind,
        };
    }

    fn traceMeta(self: *const Engine, sig: u64) trace.CrashMeta {
        return .{
            .part_id = @backingInt(self.cfg.device),
            .elf_digest = self.elf_digest,
            .signature = sig,
            .inject_kind = self.cfg.target.kindCode(),
            .inject_addr = self.cfg.target.primaryAddress(),
            .trigger_pc = self.cfg.trigger_pc orelse 0,
            .stop_pc = self.cfg.stop_pc orelse 0,
            .seed = self.cfg.seed,
        };
    }

    fn bootToTrigger(self: *Engine) !void {
        const trigger = self.cfg.trigger_pc orelse return;
        const cpu = self.harness.primaryCpu();
        const board = self.harness.board();
        var steps: u64 = 0;
        while (cpu.regs.pc != trigger and steps < self.cfg.max_boot_instructions) {
            if (cpu.step() != null) break;
            steps += 1;
            if ((steps & 255) == 0) try board.tick(self.harness.guest(), 256);
        }
        if (cpu.regs.pc != trigger) return error.TriggerNotReached;
    }

    fn handleCrash(self: *Engine, info: oracle.CrashInfo, input: []const u8, callbacks: Callbacks) !void {
        self.last_crash_kind = info.kind;
        const rec = try self.dedup.record(&info, input.len, self.executions);
        if (rec.outcome == .duplicate) return;

        var min_buf: ?[]u8 = null;
        defer if (min_buf) |b| self.allocator.free(b);
        const final_input = if (self.cfg.minimize_crashes and input.len > 1) blk: {
            var ctx: MinCtx = .{ .engine = self, .target_sig = rec.signature };
            const check: triage.ReproCheck = .{ .context = &ctx, .checkFn = MinCtx.matches };
            const shrunk = try triage.minimize(self.allocator, input, check, self.cfg.minimize_attempts);
            min_buf = shrunk;
            break :blk shrunk;
        } else input;

        _ = try self.runOne(final_input);
        var pcs: [coverage.pc_ring_len]u32 = undefined;
        const pc_n = self.bitmap.copyRecentPcs(&pcs);
        const meta = self.traceMeta(rec.signature);
        const trace_bytes = try trace.encodeCrash(self.allocator, meta, info, final_input, pcs[0..pc_n]);
        defer self.allocator.free(trace_bytes);

        callbacks.onCrash(&.{
            .info = info,
            .signature = rec.signature,
            .minimized_input = final_input,
            .trace_bytes = trace_bytes,
        });
    }
};

fn initCorpus(allocator: std.mem.Allocator, seeds: []const []const u8) !corpus_mod.Corpus {
    var corpus = corpus_mod.Corpus.init(allocator);
    errdefer corpus.deinit();
    if (seeds.len > 0) {
        for (seeds) |seed| {
            _ = try corpus.add(seed, .{ .favored = true });
        }
    } else {
        _ = try corpus.add("\x00\x00\x00\x00", .{ .favored = true });
    }
    return corpus;
}

fn reachedStopPc(stop_pc: ?u32, pc: u32) bool {
    const spc = stop_pc orelse return false;
    return pc == spc;
}

fn inFaultHandler(cpu: *const cpu_mod.Cpu) bool {
    const act = cpu.active.running() orelse return false;
    return act.number >= 3 and act.number <= 7;
}

const MinCtx = struct {
    engine: *Engine,
    target_sig: u64,

    fn matches(context: *anyopaque, candidate: []const u8) bool {
        const self: *MinCtx = @ptrCast(@alignCast(context));
        const res = self.engine.runOne(candidate) catch return false;
        const crash = res.crash orelse return false;
        return triage.crashSignature(&crash) == self.target_sig;
    }
};

// --- tests ---

const CrashCapture = struct {
    allocator: std.mem.Allocator,
    count: usize = 0,
    last_input: []u8 = &.{},
    last_trace: []u8 = &.{},

    fn deinit(self: *CrashCapture) void {
        if (self.last_input.len > 0) self.allocator.free(self.last_input);
        if (self.last_trace.len > 0) self.allocator.free(self.last_trace);
    }

    fn onCrash(ctx: *anyopaque, crash: *const CrashArtifact) void {
        const self: *CrashCapture = @ptrCast(@alignCast(ctx));
        self.count += 1;
        if (self.last_input.len > 0) self.allocator.free(self.last_input);
        if (self.last_trace.len > 0) self.allocator.free(self.last_trace);
        self.last_input = self.allocator.dupe(u8, crash.minimized_input) catch &.{};
        self.last_trace = self.allocator.dupe(u8, crash.trace_bytes) catch &.{};
    }
};

test "Engine discovers, minimizes, and traces bare-metal Cortex-M85 crash via CoW resets" {
    const allocator = std.testing.allocator;
    const elf_bytes = try smoke.buildElf(allocator);
    defer allocator.free(elf_bytes);

    var engine = try Engine.init(allocator, std.testing.io, elf_bytes, .{
        .device = .ra8d2,
        .target = .{ .ram = .{
            .address = smoke.target_buf_addr,
            .max_len = 32,
            .ptr_reg = 0,
            .len_reg = 1,
        } },
        .trigger_pc = smoke.trigger_pc,
        .stop_pc = smoke.stop_pc,
        .max_instructions = 200,
        .max_iterations = 2000,
        .max_input_len = 16,
        .seed = 0xC15A_04E1,
        .minimize_crashes = true,
    }, null, null, &.{"AAAA"});
    defer engine.deinit();

    var cap: CrashCapture = .{ .allocator = allocator };
    defer cap.deinit();

    const start_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds;
    const sum = try engine.run(.{ .context = &cap, .onCrashFn = CrashCapture.onCrash });
    const elapsed_ns = std.Io.Clock.awake.now(std.testing.io).nanoseconds - start_ns;

    try std.testing.expectEqual(@as(u64, 2000), sum.executions);
    try std.testing.expect(sum.edges_covered >= 4);
    try std.testing.expect(sum.unique_crashes >= 1);
    try std.testing.expect(cap.count >= 1);
    try std.testing.expectEqualStrings("RA8!", cap.last_input);

    var decoded = try trace.decode(allocator, cap.last_trace);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("RA8!", decoded.repro.input);
    try std.testing.expect(decoded.repro.pc_trace.len > 0);
    try std.testing.expect(elapsed_ns < 2_000_000_000);
}
