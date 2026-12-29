//! Time-travel rewind and branching RPC handlers (`seek`, `rcont`,
//! `step_back`, `branch_*`) for `ra8_emulator.wasm` (RA8EMU-1611).
const api = @import("ra8_session").api;
const ClockIo = @import("io.zig").ClockIo;
const events = @import("events.zig");
const ext = @import("proto_ext.zig");
const lifecycle = @import("ra8_session").history_lifecycle;
const proto = @import("proto.zig");
const Runtime = @import("runtime.zig").Runtime;
const transport = @import("ra8_session").transport;

const rpc = proto.rpc;
const Ack = rpc.Outcome(proto.Ack);
const ack_ok: Ack = .{ .ok = .{ .accepted = 1 } };

fn coreOf(c: proto.Core) api.Core {
    return @fromBackingInt(@intCast(@backingInt(c)));
}

fn appErr(comptime Reply: type, code: u16) rpc.Outcome(Reply) {
    return .{ .err = proto.appCode(code) };
}

pub fn seek(rt: *Runtime, args: ext.Seek) Ack {
    const h = &(rt.harness orelse return appErr(proto.Ack, proto.app_codes.no_session));
    _ = h.transport().command(.{ .seek = .{ .target = args.target } }) catch |err| switch (err) {
        error.InvalidArgs => return .{ .err = .bad_args },
        error.HistoryBroken => return appErr(proto.Ack, proto.app_codes.history),
        else => return appErr(proto.Ack, proto.app_codes.refused),
    };
    return ack_ok;
}

pub fn rcont(rt: *Runtime, _: proto.CoreOnly) Ack {
    const h = &(rt.harness orelse return appErr(proto.Ack, proto.app_codes.no_session));
    _ = h.transport().command(.{ .rcont = {} }) catch |err| switch (err) {
        error.HistoryBroken => return appErr(proto.Ack, proto.app_codes.history),
        else => return appErr(proto.Ack, proto.app_codes.refused),
    };
    return ack_ok;
}

pub fn stepBack(rt: *Runtime, args: proto.CoreOnly) Ack {
    const h = &(rt.harness orelse return appErr(proto.Ack, proto.app_codes.no_session));
    if (h.transport().job != null) return appErr(proto.Ack, proto.app_codes.refused);
    const sess = h.session();
    sess.stepBack(coreOf(args.core)) catch |err| switch (err) {
        error.CoreNotAttached => return appErr(proto.Ack, proto.app_codes.no_core),
        error.NoHistory => return appErr(proto.Ack, proto.app_codes.history),
        else => return appErr(proto.Ack, proto.app_codes.refused),
    };
    rt.feeds.pending_stop = events.stoppedOf(sess, args.core, .{ .stop = .stepped });
    _ = rt.media.refreshFramebuffer(h) catch 0;
    return ack_ok;
}

pub fn branchList(rt: *Runtime, _: proto.CoreOnly) rpc.Outcome(ext.BranchList) {
    const sess = rt.session() orelse return appErr(ext.BranchList, proto.app_codes.no_session);
    const router = sess.fork_router orelse return appErr(ext.BranchList, proto.app_codes.history);
    const graph = router.graph orelse return appErr(ext.BranchList, proto.app_codes.history);
    const info = lifecycle.list(rt.allocator, graph, router.active_line) catch {
        return appErr(ext.BranchList, proto.app_codes.refused);
    };
    defer rt.allocator.free(info);

    const room = @min(rt.scratch.len / ext.branch_item_bytes, ext.branch_max_items);
    const n = @min(info.len, room);
    for (info[0..n], 0..) |item, i| {
        var flags: u8 = 0;
        if (item.is_live) flags |= 1;
        if (item.is_kept) flags |= 2;
        if (item.is_pinned) flags |= 4;
        ext.putBranch(rt.scratch, i, .{
            .id = item.id,
            .parent = item.parent,
            .fork_r = item.fork_at.r,
            .recorded_end_r = item.recorded_end.r,
            .child_count = item.child_count,
            .reason = @backingInt(item.reason),
            .flags = flags,
        });
    }
    return .{ .ok = .{ .count = @intCast(n), .bytes = rt.scratch[0 .. n * ext.branch_item_bytes] } };
}

pub fn branchSwitch(rt: *Runtime, args: ext.BranchSwitch) Ack {
    const h = &(rt.harness orelse return appErr(proto.Ack, proto.app_codes.no_session));
    lifecycle.switchBranch(h.session(), h.transport(), args.branch) catch |err| switch (err) {
        error.NoHistory => return appErr(proto.Ack, proto.app_codes.history),
        else => return appErr(proto.Ack, proto.app_codes.refused),
    };
    return ack_ok;
}

pub fn branchDelete(rt: *Runtime, args: ext.BranchDelete) Ack {
    const sess = rt.session() orelse return appErr(proto.Ack, proto.app_codes.no_session);
    _ = lifecycle.removeBranch(sess, args.branch, args.confirm != 0) catch |err| switch (err) {
        error.NoHistory => return appErr(proto.Ack, proto.app_codes.history),
        else => return appErr(proto.Ack, proto.app_codes.refused),
    };
    return ack_ok;
}

pub fn branchConfirmFork(rt: *Runtime, _: ext.BranchConfirmFork) Ack {
    const sess = rt.session() orelse return appErr(proto.Ack, proto.app_codes.no_session);
    sess.confirmFork() catch return appErr(proto.Ack, proto.app_codes.refused);
    return ack_ok;
}

pub fn branchCancelFork(rt: *Runtime, _: ext.BranchCancelFork) Ack {
    const sess = rt.session() orelse return appErr(proto.Ack, proto.app_codes.no_session);
    sess.cancelFork();
    return ack_ok;
}

pub fn branchStatus(rt: *Runtime, _: proto.CoreOnly) rpc.Outcome(ext.ForkStatus) {
    const sess = rt.session() orelse return appErr(ext.ForkStatus, proto.app_codes.no_session);
    if (sess.forkPending()) |pending| {
        return .{ .ok = .{
            .pending = 1,
            .reason = @backingInt(pending.reason),
            .branch = pending.position.branch,
            .r = pending.position.r,
        } };
    }
    return .{ .ok = .{ .pending = 0, .reason = 0, .branch = 0, .r = 0 } };
}

/// Pump an active transport job (e.g. `seek` or `rcont`) by one bounded slice
/// and emit a `TransportEvent` if a client subscribed to `.transport`.
pub fn pumpTransport(rt: *Runtime, writer: ?*events.FrameWriter) void {
    const h = &(rt.harness orelse return);
    const plane = h.transport();
    const sess = h.session();
    if (sess.persistent_recorder) |rec| {
        rec.maybeCommit(rec.now()) catch {
            rt.feeds.dropped_events +%= 1;
        };
    }
    if (plane.job == null) return;
    const now_ns: u64 = rt.clock.host_time_ns;
    const wall: transport.Wall = .{ .context = &rt.clock, .nowFn = clockNow };
    const pumped = plane.pump(wall, now_ns +| 5_000_000) catch return;
    const cur_ns = sess.now() catch 0;
    if (pumped.finished) |fin| {
        const stop = events.stoppedOf(sess, @fromBackingInt(@intCast(@backingInt(fin.core))), fin.ended);
        if (fin.ended != .count) rt.feeds.pending_stop = stop;
        _ = rt.media.refreshFramebuffer(h) catch 0;
        if (writer) |w| emitTransport(rt, w, pumped.report, stop, 0, cur_ns, 1);
        return;
    }
    if (writer) |w| {
        const zero: proto.Stopped = .{ .core = .cpu0, .reason = .count, .address = 0, .detail = 0 };
        emitTransport(rt, w, pumped.report, zero, 0, cur_ns, 0);
    }
}

fn emitTransport(
    rt: *Runtime,
    writer: *events.FrameWriter,
    report: anytype,
    stop: proto.Stopped,
    from_ns: u64,
    to_ns: u64,
    finished: u8,
) void {
    if (!rt.feeds.wants(.cpu0, .transport) and !rt.feeds.wants(.cpu1, .transport)) return;
    const ev: ext.TransportEvent = .{
        .epoch = report.epoch,
        .phase = @backingInt(report.phase),
        .target_ns = report.progress.target_ns orelse 0,
        .reached_ns = if (finished != 0) to_ns else (report.progress.reached_ns orelse to_ns),
        .slices = report.progress.slices,
        .finished = finished,
        .core = stop.core,
        .from_ns = from_ns,
        .to_ns = to_ns,
        .reason = stop.reason,
        .address = stop.address,
    };
    writer.emitEvent(ext.TransportEvent, .transport, ev, rt.encode_buf) catch {
        rt.feeds.dropped_events +%= 1;
    };
}

fn clockNow(context: *anyopaque) u64 {
    const clock: *const ClockIo = @ptrCast(@alignCast(context));
    return clock.host_time_ns;
}
