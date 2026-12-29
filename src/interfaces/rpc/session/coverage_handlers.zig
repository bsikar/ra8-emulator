//! Session RPC coverage handlers (`coverage.snapshot` = 0x01AB, `coverage.reset` = 0x01AC).
//!
//! `coverage.snapshot` returns the exact JSON payload produced by
//! `ra8_session.step_hook.coverage.json_report` inside `SnapshotReply.json`.
//! `coverage.reset` clears the target core's recorded blocks, branches, and MC/DC state.
const builtin = @import("builtin");
const std = @import("std");

const heap = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

const cpu_coverage = @import("ra8_chip").core.cpu.coverage;
const handlers = @import("handlers.zig");
const lifecycle = @import("lifecycle.zig");
const observer_guard = @import("observer_guard.zig");
const proto = @import("rpc.zig");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");

const session_coverage = ra8_session.step_hook.coverage;

/// Reply payload for `coverage.snapshot` (`0x01AB`).
pub const SnapshotReply = struct {
    json: []const u8,

    pub const max_len = .{ .json = proto.max_payload };
};

pub const Outcome = rpc.Outcome(SnapshotReply);

/// Per-session hook providing read and reset access to core coverage trackers.
pub const Coverage = struct {
    context: *anyopaque,
    recorderFn: *const fn (*anyopaque, usize) ?*const cpu_coverage.Recorder,
    mcdcFn: ?*const fn (*anyopaque, usize) ?*const cpu_coverage.McdcTracker = null,
    resetFn: *const fn (*anyopaque, usize) void,
};

/// Route table entries registered in `server.zig`.
pub const routes = .{
    .{ @backingInt(proto.Method.coverage_snapshot), lifecycle.guard(.coverage_snapshot, snapshot) },
    .{ @backingInt(proto.Method.coverage_reset), lifecycle.guard(.coverage_reset, reset) },
};

/// `coverage.snapshot` (`0x01AB`): return JSON coverage report matching `json_report.zig`.
pub fn snapshot(context: *handlers.Context, args: proto.CoreOnly) Outcome {
    const which = handlers.core(args.core);
    if (context.session) |sess| {
        if (!sess.hasCore(which)) return refuse(handlers.app_codes.no_core);
    }
    const hook = context.coverage orelse return refuse(handlers.app_codes.refused);
    const core_idx: usize = @backingInt(args.core);
    const rec = hook.recorderFn(hook.context, core_idx) orelse return refuse(handlers.app_codes.refused);
    const mcdc_summary: ?cpu_coverage.mcdc.Summary = if (hook.mcdcFn) |mcdc_fn|
        if (mcdc_fn(hook.context, core_idx)) |tracker| tracker.summary() else null
    else
        null;

    const base_alloc = context.gpa orelse heap;
    var arena = std.heap.ArenaAllocator.init(base_alloc);
    defer arena.deinit();
    const alloc = arena.allocator();

    const blocks = alloc.alloc(cpu_coverage.recorder.BlockHit, rec.blocks_used) catch {
        return refuse(handlers.app_codes.refused);
    };
    const branches = alloc.alloc(cpu_coverage.recorder.BranchHit, rec.branches_used) catch {
        return refuse(handlers.app_codes.refused);
    };
    const snap = rec.snapshot(blocks, branches);
    const image = handlers.imageOf(context, which);

    var report = session_coverage.mapper.build(alloc, image, snap, mcdc_summary) catch {
        return refuse(handlers.app_codes.refused);
    };
    defer report.deinit(alloc);

    const room = @min(context.scratch.len, SnapshotReply.max_len.json);
    var writer: std.Io.Writer = .fixed(context.scratch[0..room]);
    session_coverage.json_report.write(&writer, &report) catch |err| {
        if (err == error.WriteFailed) return refuse(handlers.app_codes.too_long);
        return refuse(handlers.app_codes.refused);
    };
    return .{ .ok = .{ .json = writer.buffered() } };
}

/// `coverage.reset` (`0x01AC`): reset recorded coverage counters for the requested core.
pub fn reset(context: *handlers.Context, args: proto.CoreOnly) handlers.Ack {
    const which = handlers.core(args.core);
    if (context.session) |sess| {
        if (!sess.hasCore(which)) return .{ .err = @fromBackingInt(handlers.app_codes.no_core) };
    }
    const hook = context.coverage orelse return .{ .err = @fromBackingInt(handlers.app_codes.refused) };
    hook.resetFn(hook.context, @backingInt(args.core));
    return .{ .ok = .{ .accepted = 1 } };
}

fn refuse(code: u16) Outcome {
    return .{ .err = @fromBackingInt(@intCast(code)) };
}

test "coverage opcodes are registered in server routes and observer guard" {
    try std.testing.expectEqual(@as(u16, 0x01AB), @backingInt(proto.Method.coverage_snapshot));
    try std.testing.expectEqual(@as(u16, 0x01AC), @backingInt(proto.Method.coverage_reset));
    try std.testing.expect(observer_guard.isReadOnlyMethod(0x01AB));
    try std.testing.expect(!observer_guard.isReadOnlyMethod(0x01AC));

    var found_snap = false;
    var found_reset = false;
    inline for (session_server.routes) |route| {
        if (route[0] == @backingInt(proto.Method.coverage_snapshot)) found_snap = true;
        if (route[0] == @backingInt(proto.Method.coverage_reset)) found_reset = true;
    }
    try std.testing.expect(found_snap);
    try std.testing.expect(found_reset);
}

test "coverage.snapshot returns valid json_report JSON and coverage.reset clears counts" {
    var harness: Harness = .{};
    harness.recorder.enable();
    harness.mcdc.enable();
    harness.recorder.recordBlock(0x0200_0100);
    harness.recorder.recordBlock(0x0200_0100);
    harness.recorder.recordBranch(0x0200_0104, true);
    harness.mcdc.recordConditionOutcome(1, 2, 0b11, true);
    harness.mcdc.recordConditionOutcome(1, 2, 0b10, false);
    harness.mcdc.recordConditionOutcome(1, 2, 0b01, false);

    var scratch: [4096]u8 = undefined;
    var ctx: handlers.Context = .{
        .scratch = &scratch,
        .gpa = std.testing.allocator,
        .coverage = harness.hook(),
    };

    const reply = switch (snapshot(&ctx, .{ .core = .cpu0 })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, reply.json, .{});
    defer parsed.deinit();

    const summary = parsed.value.object.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 2), summary.get("unmapped_blocks").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("unmapped_branches").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("mcdc_decisions_total").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("mcdc_decisions_covered").?.integer);
    try std.testing.expectEqual(@as(f64, 100.0), summary.get("mcdc_pct").?.float);

    const ack = switch (reset(&ctx, .{ .core = .cpu0 })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u8, 1), ack.accepted);

    const after = switch (snapshot(&ctx, .{ .core = .cpu0 })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    const after_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, after.json, .{});
    defer after_parsed.deinit();
    const after_summary = after_parsed.value.object.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 0), after_summary.get("unmapped_blocks").?.integer);
    try std.testing.expectEqual(@as(i64, 0), after_summary.get("mcdc_decisions_total").?.integer);
}

test "coverage.snapshot refuses missing hook and reports too_long on small buffer" {
    var scratch: [16]u8 = undefined;
    var ctx_none: handlers.Context = .{ .scratch = &scratch, .gpa = std.testing.allocator };
    switch (snapshot(&ctx_none, .{ .core = .cpu0 })) {
        .ok => return error.TestUnexpectedResult,
        .err => |code| try std.testing.expectEqual(handlers.app_codes.refused, @backingInt(code)),
    }

    var harness: Harness = .{};
    var ctx_small: handlers.Context = .{
        .scratch = &scratch,
        .gpa = std.testing.allocator,
        .coverage = harness.hook(),
    };
    switch (snapshot(&ctx_small, .{ .core = .cpu0 })) {
        .ok => return error.TestUnexpectedResult,
        .err => |code| try std.testing.expectEqual(handlers.app_codes.too_long, @backingInt(code)),
    }
}

const Harness = struct {
    recorder: cpu_coverage.Recorder = .{},
    mcdc: cpu_coverage.McdcTracker = .{},

    fn hook(self: *Harness) Coverage {
        return .{
            .context = self,
            .recorderFn = getRecorder,
            .mcdcFn = getMcdc,
            .resetFn = doReset,
        };
    }

    fn getRecorder(ctx: *anyopaque, core_idx: usize) ?*const cpu_coverage.Recorder {
        if (core_idx != 0) return null;
        const self: *Harness = @ptrCast(@alignCast(ctx));
        return &self.recorder;
    }

    fn getMcdc(ctx: *anyopaque, core_idx: usize) ?*const cpu_coverage.McdcTracker {
        if (core_idx != 0) return null;
        const self: *Harness = @ptrCast(@alignCast(ctx));
        return &self.mcdc;
    }

    fn doReset(ctx: *anyopaque, core_idx: usize) void {
        if (core_idx != 0) return;
        const self: *Harness = @ptrCast(@alignCast(ctx));
        self.recorder.reset();
        self.mcdc.reset();
    }
};
