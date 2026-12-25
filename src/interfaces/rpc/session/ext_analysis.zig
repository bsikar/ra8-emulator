//! Regression, reverse-watch bisect, dual-core sync, timeline summary, and
//! `.ra8bundle` failure capsule superpower handlers:
//! - `0x01D9` `regression_compare`
//! - `0x01DB` `reverse_watch_bisect`
//! - `0x01DC` `dual_core_sync_status`
//! - `0x01DD` `session_timeline_summary`
//! - `0x01DE` `open_failure_capsule`
const std = @import("std");

const chip = @import("ra8_chip");
const ext_wire_a = @import("ext_wire_analysis.zig");
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const rpc = @import("ra8_rpc_wire");
const session_lib = @import("ra8_session");
const snapshot = @import("ra8_snapshot");

const bundle = snapshot.bundle;
const state_digest = session_lib.history_state_digest;
const state_memory = session_lib.history_state_memory;

fn appErr(comptime T: type, code_u16: u16) rpc.Outcome(T) {
    return .{ .err = @fromBackingInt(@intCast(code_u16)) };
}

/// 0x01D9: Compare candidate ELF against active session image in isolated RAM.
pub fn regressionCompare(
    context: *handlers.Context,
    args: ext_wire_a.RegressionCompareAsk,
) rpc.Outcome(ext_wire_a.RegressionCompareReply) {
    const h = context.ext.owner_harness orelse {
        return appErr(ext_wire_a.RegressionCompareReply, proto.app_codes.no_session);
    };
    const gpa = context.gpa orelse return appErr(ext_wire_a.RegressionCompareReply, proto.app_codes.refused);
    const io = context.ext.io orelse return appErr(ext_wire_a.RegressionCompareReply, proto.app_codes.refused);
    if (args.candidate_elf.len == 0) return .{ .err = .bad_args };

    const orig_bytes: []const u8 = if (args.core == .cpu1)
        h.state.loading.loaded[1] orelse return appErr(ext_wire_a.RegressionCompareReply, proto.app_codes.no_core)
    else
        h.state.bytes;

    const report = session_lib.history_elf_compare.compare(gpa, orig_bytes, args.candidate_elf) catch {
        return .{ .err = .bad_args };
    };

    const budget = @min(@max(args.budget_steps, 1), 100_000);
    const replay = compareIsolatedRuns(gpa, io, h.board().desc(), orig_bytes, args.candidate_elf, budget) catch {
        return .{ .err = .failed };
    };

    const verdict: ext_wire_a.RegressionVerdict = if (replay.diverged)
        .diverged
    else if (!report.identical())
        .structural_diff
    else
        .compatible;

    const cap = @min(context.scratch.len, 8192);
    var w: std.Io.Writer = .fixed(context.scratch[0..cap]);
    w.print(
        "verdict={s} seg_changed={d} sym=+{d}/-{d}/~{d} pc_exp=0x{x:0>8} pc_act=0x{x:0>8}",
        .{
            @tagName(verdict),
            report.segments_changed,
            report.symbols_added,
            report.symbols_removed,
            report.symbols_moved + report.symbols_resized,
            replay.pc_expected,
            replay.pc_actual,
        },
    ) catch |err| std.log.warn("regression_compare detail truncated: {s}", .{@errorName(err)});

    return .{ .ok = .{
        .verdict = verdict,
        .diverging_checkpoint = if (replay.diverged) 1 else 0,
        .pc_expected = replay.pc_expected,
        .pc_actual = replay.pc_actual,
        .added_symbols = report.symbols_added,
        .removed_symbols = report.symbols_removed,
        .changed_symbols = report.symbols_moved + report.symbols_resized,
        .detail = w.buffered(),
    } };
}

fn runIsolated(
    gpa: std.mem.Allocator,
    io: std.Io,
    machine: *const chip.core.machine.Machine,
    elf: []const u8,
    budget: u64,
) !struct { digest: state_digest.Digest, pc: u32 } {
    var h = try session_lib.harness.open(gpa, io, .{
        .elf_bytes = elf,
        .machine = machine,
        .history_frames = 0,
        .checkpoint_every = 0,
        .files = null,
    });
    defer h.deinit();
    try h.session().setRunBudget(.cpu0, budget);
    _ = try h.session().run(.cpu0, .cont);
    var snap = std.Io.Writer.Allocating.init(gpa);
    defer snap.deinit();
    try h.state.files.writeTo(&snap.writer);
    const d = try state_digest.digest(snap.written(), .{ .a = null, .b = null });
    return .{ .digest = d, .pc = h.primaryCpu().regs.pc };
}

fn compareIsolatedRuns(
    gpa: std.mem.Allocator,
    io: std.Io,
    machine: *const chip.core.machine.Machine,
    orig_elf: []const u8,
    cand_elf: []const u8,
    budget: u64,
) !struct { diverged: bool, pc_expected: u32, pc_actual: u32 } {
    const a = try runIsolated(gpa, io, machine, orig_elf, budget);
    const b = try runIsolated(gpa, io, machine, cand_elf, budget);
    return .{ .diverged = !std.mem.eql(u8, &a.digest, &b.digest), .pc_expected = a.pc, .pc_actual = b.pc };
}

/// 0x01DB: Read-only reverse mutation search over recorded history frames without moving live cursor.
pub fn reverseWatchBisect(
    context: *handlers.Context,
    args: ext_wire_a.ReverseWatchBisectAsk,
) rpc.Outcome(ext_wire_a.ReverseWatchBisectReply) {
    const sess = context.session orelse return appErr(ext_wire_a.ReverseWatchBisectReply, proto.app_codes.no_session);
    const c = handlers.core(args.core);
    if (!sess.hasCore(c)) return appErr(ext_wire_a.ReverseWatchBisectReply, proto.app_codes.no_core);

    var cur_buf: [4]u8 = @splat(0);
    const read_len: usize = @min(@max(args.length, 1), 4);
    sess.read(c, args.address, cur_buf[0..read_len]) catch {
        return appErr(ext_wire_a.ReverseWatchBisectReply, proto.app_codes.refused);
    };
    const cur_val = std.mem.readInt(u32, &cur_buf, .little);

    const hist = sess.history orelse return appErr(ext_wire_a.ReverseWatchBisectReply, proto.app_codes.history);
    const count: u32 = @intCast(@min(hist.count, @max(args.max_steps, 1)));
    if (count == 0) {
        return .{ .ok = .{
            .found = 0,
            .pc = 0,
            .virtual_ns = sess.now() catch 0,
            .old_value = cur_val,
            .new_value = cur_val,
            .detail = "no recorded history frames",
        } };
    }

    var back: u32 = 0;
    while (back < count) : (back += 1) {
        const frame = hist.frame(back) catch break;
        const val = extractMemWord(frame.bytes, args.address, read_len) orelse continue;
        if (val != cur_val) {
            const cap = @min(context.scratch.len, 2048);
            var w: std.Io.Writer = .fixed(context.scratch[0..cap]);
            w.print(
                "mutated between frame -{d} (0x{x:0>8}) and current (0x{x:0>8})",
                .{ back, val, cur_val },
            ) catch |err| std.log.warn("reverse_watch_bisect detail truncated: {s}", .{@errorName(err)});
            return .{ .ok = .{
                .found = 1,
                .pc = frame.pc,
                .virtual_ns = frame.at_ns,
                .old_value = val,
                .new_value = cur_val,
                .detail = w.buffered(),
            } };
        }
    }

    return .{ .ok = .{
        .found = 0,
        .pc = sess.register(c, .pc) catch 0,
        .virtual_ns = sess.now() catch 0,
        .old_value = cur_val,
        .new_value = cur_val,
        .detail = "unchanged across recorded frames",
    } };
}

fn readParsedByte(parsed: *const state_memory.Parsed, addr: u32) ?u8 {
    const canon = state_memory.canonical(addr);
    for (parsed.list()) |reg| {
        if (canon < reg.base or canon - reg.base >= reg.len) continue;
        const rel = canon - reg.base;
        var at: usize = 0;
        var i: u32 = 0;
        while (i < reg.count and at + 4 <= reg.pages.len) : (i += 1) {
            const off = std.mem.readInt(u32, reg.pages[at..][0..4], .little);
            at += 4;
            const size: usize = @min(state_memory.page, reg.len - off);
            if (at + size > reg.pages.len) break;
            if (rel >= off and rel < off + size) return reg.pages[at + (rel - off)];
            at += size;
        }
        return 0;
    }
    return null;
}

fn extractMemWord(stream: []const u8, addr: u32, read_len: usize) ?u32 {
    var reader = snapshot.file.Reader.open(stream) catch return null;
    while (reader.next() catch null) |sec| {
        if (sec.kind != .memory) continue;
        const parsed = state_memory.parse(sec.payload) catch return null;
        var buf: [4]u8 = @splat(0);
        var i: usize = 0;
        while (i < read_len) : (i += 1) {
            buf[i] = readParsedByte(&parsed, addr +% @as(u32, @intCast(i))) orelse 0;
        }
        return std.mem.readInt(u32, &buf, .little);
    }
    return null;
}

/// 0x01DC: Lockstep M85 (cpu0) + M33 (cpu1) sync, wait/park, IPC, and shared-SRAM status.
pub fn dualCoreSyncStatus(
    context: *handlers.Context,
    _: ext_wire_a.DualCoreSyncAsk,
) rpc.Outcome(ext_wire_a.DualCoreSyncReply) {
    const h = context.ext.owner_harness orelse {
        return appErr(ext_wire_a.DualCoreSyncReply, proto.app_codes.no_session);
    };

    const cpu0 = h.primaryCpu();
    const pair = h.state.files.pair;
    const board = h.board();

    var pending_1to0: u32 = 0;
    var pending_0to1: u32 = 0;
    for (board.mailbox.channels[0..2]) |ch| {
        pending_1to0 +|= @as(u32, @intCast(ch.count)) + @popCount(ch.pending);
    }
    for (board.mailbox.channels[2..4]) |ch| {
        pending_0to1 +|= @as(u32, @intCast(ch.count)) + @popCount(ch.pending);
    }

    const shared_pages: u32 = @intCast(h.state.files.store.touches().sram.count());
    const cpu1_pc: u32 = if (pair) |p| p.core.cpu.regs.pc else 0;
    const cpu1_waiting: u8 = if (pair) |p| @intFromBool(p.core.cpu.waiting != null) else 0;
    const cpu1_held: u8 = if (pair) |p| @intFromBool(p.second.state.held) else 0;
    const cpu1_retired: u64 = if (pair) |p| p.core.cpu.retired else 0;

    const cap = @min(context.scratch.len, 2048);
    var w: std.Io.Writer = .fixed(context.scratch[0..cap]);
    w.print(
        "cpu0=0x{x:0>8}({s}) cpu1={s} ipc(0->1={d},1->0={d}) sram_pages={d}",
        .{
            cpu0.regs.pc,
            if (cpu0.waiting != null) "waiting" else "running",
            if (pair != null) "attached" else "absent",
            pending_0to1,
            pending_1to0,
            shared_pages,
        },
    ) catch |err| std.log.warn("dual_core_sync_status truncated: {s}", .{@errorName(err)});

    return .{ .ok = .{
        .has_cpu1 = @intFromBool(pair != null),
        .cpu0_pc = cpu0.regs.pc,
        .cpu1_pc = cpu1_pc,
        .cpu0_waiting = @intFromBool(cpu0.waiting != null),
        .cpu1_waiting = cpu1_waiting,
        .cpu1_held = cpu1_held,
        .cpu0_retired = cpu0.retired,
        .cpu1_retired = cpu1_retired,
        .ipc_pending_0to1 = pending_0to1,
        .ipc_pending_1to0 = pending_1to0,
        .shared_sram_pages = shared_pages,
        .detail = w.buffered(),
    } };
}

/// 0x01DD: Compact <500-token situational summary of branches, time range, frames, and events.
pub fn sessionTimelineSummary(
    context: *handlers.Context,
    args: ext_wire_a.TimelineSummaryAsk,
) rpc.Outcome(ext_wire_a.TimelineSummaryReply) {
    _ = args;
    const sess = context.session orelse return appErr(ext_wire_a.TimelineSummaryReply, proto.app_codes.no_session);
    const cur_ns = sess.now() catch 0;
    const ring_frames: u32 = if (sess.history) |hist| @intCast(hist.count) else 0;
    const pipe_frames: u32 = if (context.nav.status) |st|
        @intCast(@min(st.readFn(st.context).frames, std.math.maxInt(u32)))
    else
        0;
    const cur_branch: u32 = if (sess.fork_router) |router| router.active_line else 0;
    const branch_count: u16 = if (sess.fork_router) |router|
        if (router.graph) |g| @intCast(@min(g.nodes.count(), std.math.maxInt(u16))) else 1
    else
        1;

    const cap = @min(context.scratch.len, 4096);
    var w: std.Io.Writer = .fixed(context.scratch[0..cap]);
    w.print(
        "branch={d}/{d} now_ns={d} ring_frames={d} pipe_frames={d} machine={s} pc0=0x{x:0>8}",
        .{
            cur_branch,
            branch_count,
            cur_ns,
            ring_frames,
            pipe_frames,
            sess.machine_desc.name,
            sess.register(.cpu0, .pc) catch 0,
        },
    ) catch |err| std.log.warn("timeline summary truncated: {s}", .{@errorName(err)});

    return .{ .ok = .{
        .current_branch = cur_branch,
        .branch_count = branch_count,
        .start_ns = 0,
        .end_ns = cur_ns,
        .current_ns = cur_ns,
        .checkpoint_count = ring_frames,
        .frame_count = ring_frames +| pipe_frames,
        .summary = w.buffered(),
    } };
}

const CapsuleData = struct {
    snapshot_bytes: []u8,
    part_len: usize,
    part_buf: [64]u8,
    has_recording: u8,
};

fn extractBundleCapsule(gpa: std.mem.Allocator, bytes: []const u8) !CapsuleData {
    var input: std.Io.Reader = .fixed(bytes);
    var rdr = try bundle.reader.Reader.init(gpa, &input, .{});
    defer rdr.deinit();

    var snapshot_bytes: ?[]u8 = null;
    errdefer if (snapshot_bytes) |b| gpa.free(b);

    while (try rdr.next()) |entry| {
        if (entry.kind == .snapshot) {
            snapshot_bytes = try rdr.readAlloc(gpa, 16 * 1024 * 1024);
        } else {
            var discard: std.Io.Writer.Discarding = .init(&.{});
            try rdr.copy(&discard.writer);
        }
    }

    const snap = snapshot_bytes orelse return error.MissingSnapshot;
    const part_name = rdr.metadata.value.board;
    var part_buf: [64]u8 = @splat(0);
    const plen = @min(part_name.len, part_buf.len);
    @memcpy(part_buf[0..plen], part_name[0..plen]);
    return .{
        .snapshot_bytes = snap,
        .part_len = plen,
        .part_buf = part_buf,
        .has_recording = @intFromBool(rdr.metadata.value.recording),
    };
}

/// 0x01DE: Mount an RFC 0002 `.ra8bundle` CI failure capsule primed at crash cycle with rewind armed.
pub fn openFailureCapsule(
    context: *handlers.Context,
    args: ext_wire_a.OpenFailureCapsuleAsk,
) rpc.Outcome(ext_wire_a.OpenFailureCapsuleReply) {
    const h = context.ext.owner_harness orelse {
        return appErr(ext_wire_a.OpenFailureCapsuleReply, proto.app_codes.no_session);
    };
    const gpa = context.gpa orelse return appErr(ext_wire_a.OpenFailureCapsuleReply, proto.app_codes.refused);
    if (args.bundle_bytes.len == 0) return .{ .err = .bad_args };

    const cap_data = extractBundleCapsule(gpa, args.bundle_bytes) catch return .{ .err = .bad_args };
    defer gpa.free(cap_data.snapshot_bytes);

    h.state.files.readFrom(cap_data.snapshot_bytes) catch {
        return appErr(ext_wire_a.OpenFailureCapsuleReply, proto.app_codes.refused);
    };
    context.ext.state_epoch +%= 1;

    const pc = h.primaryCpu().regs.pc;
    const vns = h.session().now() catch 0;
    if (h.session().history) |hist| {
        if (hist.capacity > 0) {
            hist.capture(pc, 0, vns) catch |err| {
                std.log.warn("open_failure_capsule rewind arm failed: {s}", .{@errorName(err)});
            };
        }
    }

    const plen = @min(cap_data.part_len, context.scratch.len);
    @memcpy(context.scratch[0..plen], cap_data.part_buf[0..plen]);
    return .{ .ok = .{
        .accepted = 1,
        .core_count = if (h.state.files.pair != null) 2 else 1,
        .pc = pc,
        .virtual_ns = vns,
        .has_recording = cap_data.has_recording,
        .part = context.scratch[0..plen],
    } };
}
