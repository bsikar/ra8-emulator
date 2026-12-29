//! Public configuration, callback, and result types for the fuzzing engine
//! (RA8EMU-1435..1443). Pure in-memory (ADR 0004 D20).
const coverage = @import("coverage.zig");
const inject = @import("inject.zig");
const machine_mod = @import("ra8_chip").core.machine;
const mutator_mod = @import("mutator.zig");
const oracle = @import("oracle.zig");
const part = @import("ra8_chip").core.part;
const smoke = @import("smoke.zig");

const default_ram: inject.RamTarget = .{
    .address = smoke.target_buf_addr,
    .max_len = 256,
    .ptr_reg = 0,
    .len_reg = 1,
};

pub const Config = struct {
    device: part.Part = .ra8d2,
    machine: ?*const machine_mod.Machine = null,
    target: inject.Target = .{ .ram = default_ram },
    trigger_pc: ?u32 = null,
    stop_pc: ?u32 = null,
    max_boot_instructions: u64 = 500_000,
    max_instructions: u64 = 50_000,
    max_iterations: u64 = 1_000,
    max_input_len: usize = 256,
    seed: u64 = 0x5241_3846,
    structure: mutator_mod.StructureHint = .raw,
    oracle: oracle.Config = .{},
    minimize_crashes: bool = true,
    minimize_attempts: usize = 256,
    /// Force unconditional peripheral restore on every fuzz iteration. When
    /// false, `GuestSnapshot` still auto-escalates if peripheral MMIO writes or
    /// a mounted `CustomPart` are detected.
    full_periph_restore: bool = false,
    bus_errors: bool = false,
};

pub const CrashArtifact = struct {
    info: oracle.CrashInfo,
    signature: u64,
    minimized_input: []const u8,
    trace_bytes: []const u8,
};

pub const Progress = struct {
    executions: u64,
    edges_covered: usize,
    corpus_size: usize,
    unique_crashes: usize,
};

/// Optional host/coordinator callbacks for persisting artifacts and syncing
/// multi-core workers without performing host file I/O inside `src/session/`.
pub const Callbacks = struct {
    context: ?*anyopaque = null,
    onNewCorpusFn: ?*const fn (ctx: *anyopaque, data: []const u8, edges: usize) void = null,
    onCrashFn: ?*const fn (ctx: *anyopaque, crash: *const CrashArtifact) void = null,
    shouldStopFn: ?*const fn (ctx: *anyopaque) bool = null,
    onProgressFn: ?*const fn (ctx: *anyopaque, progress: Progress) void = null,
    syncBitmapFn: ?*const fn (ctx: *anyopaque, virgin: *[coverage.map_size]u8) void = null,

    pub fn shouldStop(self: Callbacks) bool {
        return if (self.context) |c| if (self.shouldStopFn) |f| f(c) else false else false;
    }

    pub fn onNewCorpus(self: Callbacks, data: []const u8, edges: usize) void {
        if (self.context) |c| if (self.onNewCorpusFn) |f| f(c, data, edges);
    }

    pub fn onCrash(self: Callbacks, crash: *const CrashArtifact) void {
        if (self.context) |c| if (self.onCrashFn) |f| f(c, crash);
    }

    pub fn onProgress(self: Callbacks, progress: Progress) void {
        if (self.context) |c| if (self.onProgressFn) |f| f(c, progress);
    }

    pub fn syncBitmap(self: Callbacks, virgin: *[coverage.map_size]u8) void {
        if (self.context) |c| if (self.syncBitmapFn) |f| f(c, virgin);
    }
};

pub const ExecResult = struct {
    instructions: u64 = 0,
    crash: ?oracle.CrashInfo = null,
    new_cov: coverage.NewCoverage = .none,
};

pub const RunSummary = struct {
    executions: u64 = 0,
    edges_covered: usize = 0,
    corpus_size: usize = 0,
    total_crashes: u64 = 0,
    unique_crashes: usize = 0,
    cow_restores: u64 = 0,
    cow_pages_restored: u64 = 0,
    cow_cached_pages: usize = 0,
    last_crash_kind: ?oracle.CrashKind = null,
};

test "fuzz types Callbacks are null-safe no-ops without context or hooks" {
    const empty: Callbacks = .{};
    var virgin: [coverage.map_size]u8 = @splat(0xFF);
    const crash: CrashArtifact = .{
        .info = .{ .kind = .hard_fault, .pc = 0x100, .lr = 0, .sp = 0x2200_1000 },
        .signature = 0x1234,
        .minimized_input = "a",
        .trace_bytes = &.{},
    };
    try std.testing.expect(!empty.shouldStop());
    empty.onNewCorpus("x", 1);
    empty.onCrash(&crash);
    empty.onProgress(.{ .executions = 1, .edges_covered = 1, .corpus_size = 1, .unique_crashes = 0 });
    empty.syncBitmap(&virgin);
    var dummy: u8 = 0;
    const no_fns: Callbacks = .{ .context = &dummy };
    try std.testing.expect(!no_fns.shouldStop());
}

test "fuzz types Callbacks dispatch all five hooks when wired with context" {
    var rec: FuzzCbRec = .{ .stop = true };
    const cbs: Callbacks = .{
        .context = &rec,
        .shouldStopFn = FuzzCbRec.shouldStopFn,
        .onNewCorpusFn = FuzzCbRec.onNewCorpusFn,
        .onCrashFn = FuzzCbRec.onCrashFn,
        .onProgressFn = FuzzCbRec.onProgressFn,
        .syncBitmapFn = FuzzCbRec.syncBitmapFn,
    };
    var virgin: [coverage.map_size]u8 = @splat(0xFF);
    const crash: CrashArtifact = .{
        .info = .{ .kind = .hard_fault, .pc = 0x200, .lr = 0, .sp = 0x2200_1000 },
        .signature = 0xBEEF,
        .minimized_input = "zz",
        .trace_bytes = &.{},
    };
    try std.testing.expect(cbs.shouldStop());
    cbs.onNewCorpus("abc", 7);
    cbs.onCrash(&crash);
    cbs.onProgress(.{ .executions = 42, .edges_covered = 7, .corpus_size = 2, .unique_crashes = 1 });
    cbs.syncBitmap(&virgin);
    try std.testing.expectEqual(@as(usize, 3), rec.corpus_len);
    try std.testing.expectEqual(@as(u64, 0xBEEF), rec.crash_sig);
    try std.testing.expectEqual(@as(u64, 42), rec.progress_execs);
    try std.testing.expectEqual(@as(u8, 0xAA), virgin[0]);
}

const std = @import("std");

const FuzzCbRec = struct {
    stop: bool = false,
    corpus_len: usize = 0,
    crash_sig: u64 = 0,
    progress_execs: u64 = 0,

    fn shouldStopFn(ctx: *anyopaque) bool {
        const self: *FuzzCbRec = @ptrCast(@alignCast(ctx));
        return self.stop;
    }

    fn onNewCorpusFn(ctx: *anyopaque, data: []const u8, _: usize) void {
        const self: *FuzzCbRec = @ptrCast(@alignCast(ctx));
        self.corpus_len = data.len;
    }

    fn onCrashFn(ctx: *anyopaque, crash: *const CrashArtifact) void {
        const self: *FuzzCbRec = @ptrCast(@alignCast(ctx));
        self.crash_sig = crash.signature;
    }

    fn onProgressFn(ctx: *anyopaque, prog: Progress) void {
        const self: *FuzzCbRec = @ptrCast(@alignCast(ctx));
        self.progress_execs = prog.executions;
    }

    fn syncBitmapFn(_: *anyopaque, virgin: *[coverage.map_size]u8) void {
        virgin[0] = 0xAA;
    }
};
