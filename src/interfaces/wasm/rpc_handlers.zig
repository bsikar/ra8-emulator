//! Session RPC method router and handlers for `ra8_emulator.wasm` (RA8EMU-1446).
const std = @import("std");

const api = @import("ra8_session").api;
const events = @import("events.zig");
const ext = @import("proto_ext.zig");
const gt911 = @import("ra8_components").gt911;
const proto = @import("proto.zig");
const rpc_debug = @import("rpc_debug.zig");
const rpc_info = @import("rpc_info.zig");
const rpc_rewind = @import("rpc_rewind.zig");
const Runtime = @import("runtime.zig").Runtime;
const session_lib = @import("ra8_session");

const rpc = proto.rpc;
const Ack = rpc.Outcome(proto.Ack);
const ack_ok: Ack = .{ .ok = .{ .accepted = 1 } };

pub fn dispatch(rt: *Runtime, req: proto.Env.Request, writer: *events.FrameWriter) !void {
    const method: proto.Method = @fromBackingInt(req.method);
    switch (method) {
        .session_status => return call(rt, req, writer, proto.Empty, proto.Status, handleSessionStatus),
        .session_close => return call(rt, req, writer, proto.Empty, proto.Ack, handleSessionClose),
        .session_configure => return call(rt, req, writer, proto.Configure, proto.Ack, handleSessionConfigure),
        .load => return call(rt, req, writer, proto.Load, proto.Ack, handleLoad),
        .load_begin => return call(rt, req, writer, proto.LoadBegin, proto.Ack, handleLoadBegin),
        .load_chunk => return call(rt, req, writer, proto.LoadChunk, proto.Ack, handleLoadChunk),
        .load_end => return call(rt, req, writer, proto.CoreOnly, proto.Ack, handleLoadEnd),
        .reset_image => return call(rt, req, writer, proto.Empty, proto.Ack, handleResetImage),
        .list_cores => return call(rt, req, writer, proto.Empty, proto.CoreList, handleListCores),
        .run => return call(rt, req, writer, proto.Run, proto.Ack, handleRun),
        .pause => return call(rt, req, writer, proto.CoreOnly, proto.Ack, handlePause),
        .step => return call(rt, req, writer, proto.CoreOnly, proto.Ack, handleStep),
        .set_speed => return call(rt, req, writer, proto.SetSpeed, proto.Ack, handleSetSpeed),
        .set_run_budget => return call(rt, req, writer, proto.RunBudget, proto.Ack, handleSetRunBudget),
        .now => return call(rt, req, writer, proto.Now, proto.U64, handleNow),
        .interrupt => return call(rt, req, writer, proto.CoreOnly, proto.Stopped, handleInterrupt),
        .advance => return call(rt, req, writer, proto.Advance, proto.Advanced, handleAdvance),
        .read_register => return call(rt, req, writer, proto.ReadRegister, proto.U32, handleReadRegister),
        .write_register => return call(rt, req, writer, proto.WriteRegister, proto.Ack, handleWriteRegister),
        .read_memory => return call(rt, req, writer, proto.ReadMemory, proto.Memory, handleReadMemory),
        .write_memory => return call(rt, req, writer, proto.WriteMemory, proto.Ack, handleWriteMemory),
        .set_breakpoint => return call(rt, req, writer, proto.Point, proto.U32, handleSetBreakpoint),
        .clear_breakpoint => return call(rt, req, writer, proto.PointId, proto.Ack, handleClearBreakpoint),
        .set_watchpoint => return call(rt, req, writer, proto.Watch, proto.U32, handleSetWatchpoint),
        .clear_watchpoint => return call(rt, req, writer, proto.PointId, proto.Ack, handleClearWatchpoint),
        .remove_point => return call(rt, req, writer, proto.PointId, proto.U32, handleRemovePoint),
        .subscribe => return call(rt, req, writer, proto.Subscription, proto.Ack, handleSubscribe),
        .unsubscribe => return call(rt, req, writer, proto.Subscription, proto.Ack, handleUnsubscribe),
        .input => return call(rt, req, writer, proto.ScheduleInput, proto.Ack, handleInput),
        .console_input => return call(rt, req, writer, proto.ConsoleInput, proto.Ack, handleConsoleInput),
        .board_parts => return call(rt, req, writer, proto.CoreOnly, proto.BoardParts, handleBoardParts),
        .metrics => return call(rt, req, writer, proto.Empty, proto.MetricsReport, handleMetrics),
        .backtrace => return call(rt, req, writer, proto.CoreOnly, ext.Backtrace, rpc_debug.backtrace),
        .locals => return call(rt, req, writer, proto.CoreOnly, ext.Locals, rpc_debug.locals),
        .locals_at => return call(rt, req, writer, ext.CoreFrame, ext.Locals, rpc_debug.localsAt),
        .disasm => return call(rt, req, writer, ext.DisasmAsk, ext.DisasmReply, rpc_debug.disasm),
        .disassemble => return call(rt, req, writer, ext.Disassemble, ext.Disassembly, rpc_debug.disassemble),
        .seek => return call(rt, req, writer, ext.Seek, proto.Ack, rpc_rewind.seek),
        .rcont => return call(rt, req, writer, proto.CoreOnly, proto.Ack, rpc_rewind.rcont),
        .step_back => return call(rt, req, writer, proto.CoreOnly, proto.Ack, rpc_rewind.stepBack),
        .branch_list => return call(rt, req, writer, proto.CoreOnly, ext.BranchList, rpc_rewind.branchList),
        .branch_switch => return call(rt, req, writer, ext.BranchSwitch, proto.Ack, rpc_rewind.branchSwitch),
        .branch_delete => return call(rt, req, writer, ext.BranchDelete, proto.Ack, rpc_rewind.branchDelete),
        .branch_confirm_fork => return call(
            rt,
            req,
            writer,
            ext.BranchConfirmFork,
            proto.Ack,
            rpc_rewind.branchConfirmFork,
        ),
        .branch_cancel_fork => return call(
            rt,
            req,
            writer,
            ext.BranchCancelFork,
            proto.Ack,
            rpc_rewind.branchCancelFork,
        ),
        .branch_status => return call(rt, req, writer, proto.CoreOnly, ext.ForkStatus, rpc_rewind.branchStatus),
        else => return respond(writer, req.id, .{ .err = .unknown_method }),
    }
}

fn call(
    rt: *Runtime,
    req: proto.Env.Request,
    writer: *events.FrameWriter,
    comptime Args: type,
    comptime Reply: type,
    comptime handler: fn (*Runtime, Args) rpc.Outcome(Reply),
) !void {
    const args = rpc.codec.decode(Args, req.args) catch return respond(writer, req.id, .{ .err = .bad_args });
    switch (handler(rt, args)) {
        .ok => |reply| {
            const encoded = rpc.codec.encode(Reply, reply, rt.encode_buf) catch {
                return respond(writer, req.id, .{ .err = .failed });
            };
            return respond(writer, req.id, .{ .ok = encoded });
        },
        .err => |code| return respond(writer, req.id, .{ .err = code }),
    }
}

fn respond(writer: *events.FrameWriter, id: u32, result: proto.Env.Result) !void {
    const resp: proto.Env.Response = .{ .id = id, .result = result };
    try writer.emitFrame(proto.Env.Response, rpc.Kind.response, resp);
}

fn handleSessionStatus(rt: *Runtime, _: proto.Empty) rpc.Outcome(proto.Status) {
    const machine = if (rt.session()) |sess| sess.machine_desc.name else rt.machine.name;
    return .{ .ok = .{ .loaded = @intFromBool(rt.harness != null), .machine = machine } };
}

fn handleSessionClose(rt: *Runtime, _: proto.Empty) Ack {
    rt.closeSession();
    return ack_ok;
}

fn handleSessionConfigure(rt: *Runtime, args: proto.Configure) Ack {
    rt.configure(args.machine, args.profile) catch return .{ .err = .bad_args };
    return ack_ok;
}

fn handleLoad(rt: *Runtime, args: proto.Load) Ack {
    rt.loadElf(args.core, args.image) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleLoadBegin(rt: *Runtime, args: proto.LoadBegin) Ack {
    rt.chunks.begin(rt.allocator, args.core, args.total_len, args.checksum) catch |err| {
        return refuse(proto.Ack, err);
    };
    return ack_ok;
}

fn handleLoadChunk(rt: *Runtime, args: proto.LoadChunk) Ack {
    rt.chunks.writeChunk(args.core, args.offset, args.bytes) catch |err| {
        return refuse(proto.Ack, err);
    };
    return ack_ok;
}

fn handleLoadEnd(rt: *Runtime, args: proto.CoreOnly) Ack {
    const bytes = rt.chunks.finish(args.core) catch |err| {
        rt.chunks.drop(rt.allocator);
        return refuse(proto.Ack, err);
    };
    defer rt.chunks.drop(rt.allocator);
    rt.loadElf(args.core, bytes) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleResetImage(rt: *Runtime, _: proto.Empty) Ack {
    rt.reloadLastElf() catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleListCores(rt: *Runtime, _: proto.Empty) rpc.Outcome(proto.CoreList) {
    return rpc_info.listCores(rt);
}

fn handleBoardParts(rt: *Runtime, _: proto.CoreOnly) rpc.Outcome(proto.BoardParts) {
    return rpc_info.boardParts(rt);
}

fn handleMetrics(rt: *Runtime, _: proto.Empty) rpc.Outcome(proto.MetricsReport) {
    return rpc_info.metrics(rt);
}

fn handleRun(rt: *Runtime, args: proto.Run) Ack {
    const h = &(rt.harness orelse return .{ .err = proto.appCode(proto.app_codes.no_session) });
    const sess = h.session();
    const which = coreOf(args.core);
    if (args.budget != 0) sess.setRunBudget(which, args.budget) catch |err| return refuse(proto.Ack, err);
    const cmd: api.Run = switch (args.mode) {
        .run => .run,
        .cont => .cont,
        .step => .step,
        .next => .next,
        .finish => .finish,
    };
    const ended = sess.run(which, cmd) catch |err| return refuse(proto.Ack, err);
    const stopped_core: proto.Core = @fromBackingInt(@intCast(sess.live.ended_index));
    rt.feeds.pending_stop = events.stoppedOf(sess, stopped_core, ended);
    _ = rt.media.refreshFramebuffer(h) catch 0;
    return ack_ok;
}

fn handleStep(rt: *Runtime, args: proto.CoreOnly) Ack {
    return handleRun(rt, .{ .core = args.core, .mode = .step, .budget = 0 });
}

fn handlePause(rt: *Runtime, args: proto.CoreOnly) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    sess.pause(coreOf(args.core)) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleSetSpeed(rt: *Runtime, args: proto.SetSpeed) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const factor: ?f64 = if (args.milli == 0) null else @as(f64, @floatFromInt(args.milli)) / 1000.0;
    sess.setSpeed(coreOf(args.core), factor) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleSetRunBudget(rt: *Runtime, args: proto.RunBudget) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    sess.setRunBudget(coreOf(args.core), args.instructions) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleNow(rt: *Runtime, _: proto.Now) rpc.Outcome(proto.U64) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const ns = sess.now() catch |err| return refuse(proto.U64, err);
    return .{ .ok = .{ .value = ns } };
}

fn handleInterrupt(rt: *Runtime, args: proto.CoreOnly) rpc.Outcome(proto.Stopped) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const stop = sess.interrupt(coreOf(args.core)) catch |err| return refuse(proto.Stopped, err);
    return .{ .ok = events.stoppedOf(sess, args.core, .{ .stop = stop }) };
}

fn handleAdvance(rt: *Runtime, args: proto.Advance) rpc.Outcome(proto.Advanced) {
    if (args.ns == 0) return .{ .err = .bad_args };
    const h = &(rt.harness orelse return .{ .err = proto.appCode(proto.app_codes.no_session) });
    const sess = h.session();
    const which = coreOf(args.core);
    const from = sess.now() catch |err| return refuse(proto.Advanced, err);
    const target = std.math.add(u64, from, args.ns) catch return .{ .err = .bad_args };
    const kept = sess.live.budget;
    const ended = advanceRounds(sess, which, target) catch |err| {
        restoreBudget(sess, which, kept, &rt.feeds.dropped_events);
        return refuse(proto.Advanced, err);
    };
    restoreBudget(sess, which, kept, &rt.feeds.dropped_events);
    const stop = events.stoppedOf(sess, @fromBackingInt(@intCast(sess.live.ended_index)), ended);
    rt.feeds.pending_stop = stop;
    _ = rt.media.refreshFramebuffer(h) catch 0;
    const to = sess.now() catch from;
    return .{ .ok = .{
        .core = stop.core,
        .from_ns = from,
        .to_ns = to,
        .reason = stop.reason,
        .address = stop.address,
    } };
}

fn advanceRounds(sess: *api.Session, which: api.Core, target: u64) anyerror!api.Ended {
    var ended: api.Ended = .count;
    var rounds: u32 = 0;
    while (rounds < 64) : (rounds += 1) {
        const cur = try sess.now();
        if (cur >= target) break;
        try sess.setRunBudget(which, advanceStepBudget(sess, target - cur));
        ended = try sess.run(which, .cont);
        if (ended != .count) break;
        const after = sess.now() catch break;
        if (after <= cur) break;
    }
    return ended;
}

fn advanceStepBudget(sess: *const api.Session, remaining_ns: u64) u64 {
    const rate = if (sess.time_base) |tb| tb.hz else 240_000_000;
    const raw: u128 = (@as(u128, remaining_ns) * rate) / std.time.ns_per_s;
    return @intCast(@min(@max(@as(u128, 1), raw), 2_000_000));
}

fn restoreBudget(sess: *api.Session, which: api.Core, kept: u64, dropped: *u32) void {
    sess.setRunBudget(which, kept) catch {
        dropped.* +%= 1;
    };
}

fn handleReadRegister(rt: *Runtime, args: proto.ReadRegister) rpc.Outcome(proto.U32) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const reg = registerOf(args.register) orelse return .{ .err = .bad_args };
    const val = sess.register(coreOf(args.core), reg) catch |err| return refuse(proto.U32, err);
    return .{ .ok = .{ .value = val } };
}

fn handleWriteRegister(rt: *Runtime, args: proto.WriteRegister) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const reg = registerOf(args.register) orelse return .{ .err = .bad_args };
    sess.setRegister(coreOf(args.core), reg, args.value) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleReadMemory(rt: *Runtime, args: proto.ReadMemory) rpc.Outcome(proto.Memory) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    if (args.length > proto.max_memory_bytes or args.length > rt.scratch.len) {
        return .{ .err = proto.appCode(proto.app_codes.too_long) };
    }
    const into = rt.scratch[0..args.length];
    sess.read(coreOf(args.core), args.address, into) catch |err| return refuse(proto.Memory, err);
    return .{ .ok = .{ .bytes = into } };
}

fn handleWriteMemory(rt: *Runtime, args: proto.WriteMemory) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    sess.write(coreOf(args.core), args.address, args.bytes) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleSetBreakpoint(rt: *Runtime, args: proto.Point) rpc.Outcome(proto.U32) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const id = sess.setBreakpoint(coreOf(args.core), .{ .address = args.address }) catch |err| {
        return refuse(proto.U32, err);
    };
    return .{ .ok = .{ .value = id } };
}

fn handleClearBreakpoint(rt: *Runtime, args: proto.PointId) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    sess.clearBreakpoint(coreOf(args.core), args.id) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleSetWatchpoint(rt: *Runtime, args: proto.Watch) rpc.Outcome(proto.U32) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    if (args.last < args.first) return .{ .err = .bad_args };
    const kind = std.meta.stringToEnum(@FieldType(session_lib.watch.table.Watch, "kind"), @tagName(args.access)) orelse
        return .{ .err = .bad_args };
    const watch: session_lib.watch.table.Watch = .{ .first = args.first, .last = args.last, .kind = kind };
    const id = sess.setWatchpoint(coreOf(args.core), watch) catch |err| {
        return refuse(proto.U32, err);
    };
    return .{ .ok = .{ .value = id } };
}

fn handleClearWatchpoint(rt: *Runtime, args: proto.PointId) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    sess.clearWatchpoint(coreOf(args.core), args.id) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleRemovePoint(rt: *Runtime, args: proto.PointId) rpc.Outcome(proto.U32) {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const removed = sess.removePoint(coreOf(args.core), args.id) catch |err| return refuse(proto.U32, err);
    return .{ .ok = .{ .value = @backingInt(removed) } };
}

fn handleSubscribe(rt: *Runtime, args: proto.Subscription) Ack {
    rt.feeds.subscribe(rt.session(), args) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleUnsubscribe(rt: *Runtime, args: proto.Subscription) Ack {
    rt.feeds.unsubscribe(rt.session(), args) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleInput(rt: *Runtime, args: proto.ScheduleInput) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    const which = coreOf(args.core);
    const from: gt911.Contact = .{ .x = args.x, .y = args.y };
    const queued = switch (args.kind) {
        .tap => sess.tap(which, args.at_ns, args.x, args.y),
        .swipe => sess.swipe(which, args.at_ns, from, .{ .x = args.to_x, .y = args.to_y }, args.duration_ns),
        .longpress => sess.longpress(which, args.at_ns, from, args.duration_ns),
        .button => sess.button(which, args.at_ns, switch (args.button) {
            0 => .sw1,
            1 => .sw2,
            else => return .{ .err = .bad_args },
        }),
    };
    queued catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn handleConsoleInput(rt: *Runtime, args: proto.ConsoleInput) Ack {
    const sess = rt.session() orelse return .{ .err = proto.appCode(proto.app_codes.no_session) };
    sess.consoleInput(coreOf(args.core), args.bytes) catch |err| return refuse(proto.Ack, err);
    return ack_ok;
}

fn coreOf(c: proto.Core) api.Core {
    return @fromBackingInt(@intCast(@backingInt(c)));
}

fn registerOf(reg: proto.Register) ?api.Register {
    return std.meta.stringToEnum(api.Register, @tagName(reg));
}

fn refuse(comptime Reply: type, err: anyerror) rpc.Outcome(Reply) {
    if (err == error.NoSession) return .{ .err = proto.appCode(proto.app_codes.no_session) };
    if (err == error.CoreNotAttached) return .{ .err = proto.appCode(proto.app_codes.no_core) };
    if (err == error.BadLength or err == error.BadOffset or err == error.BadChecksum or err == error.BadTopic) {
        return .{ .err = .bad_args };
    }
    return .{ .err = proto.appCode(proto.app_codes.refused) };
}

test "registerOf maps every wire Register enum to Session api.Register" {
    inline for (@typeInfo(proto.Register).@"enum".field_names) |name| {
        const reg = @field(proto.Register, name);
        try std.testing.expect(registerOf(reg) != null);
    }
}
