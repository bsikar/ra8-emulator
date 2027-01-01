//! The remote protocol's run control and threads on the Zig core
//! (RA8EMU-118).
//!
//! Each core is a thread: CPU0 is thread 1 and, with CPU1 attached
//! (RA8EMU-338), CPU1 is thread 2. `Hg`, `Hc` and a vCont action's thread
//! give the session to that core, so `g`, `m`, `s` and `c` act on it while
//! the other holds where it stopped (all-stop, scheduler locked). `c` runs budget
//! after budget, asking the poll between them whether gdb sent an
//! interrupt, and `s` runs one instruction. `bc` and `bs` put the run
//! back through the recorded window (RA8EMU-1170) and reply like a stop. The stop replies are the same
//! as gdb expects: `T05` for a break or a step, `T05watch:` and friends
//! for a watch, `T02` for an interrupt and `T0b` when the core faulted.
const std = @import("std");

const console = @import("console.zig");
const cpu_bus = @import("ra8_chip").core.cpu.bus;
const CpuType = @import("ra8_chip").core.cpu.cpu.Cpu;
const debug_session = @import("ra8_session").session;
const dwt = @import("ra8_chip").periph.dwt;
const packet = @import("packet.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rsp_dispatch = @import("dispatch.zig");
const session_api = @import("ra8_session").api;
const transport_mod = @import("ra8_session").transport;
const watch_table = @import("ra8_session").watch.table;
const zig_drive = @import("ra8_session").zig.drive;
const ZigSession = @import("ra8_session").step_hook.zig.session.ZigSession;

pub const Error = error{NoSpace};

const request_error = "E00";
const vcont_actions = "vCont;c;C;s;S";
const sigint: u8 = 0x02;
const sigtrap: u8 = 0x05;
const sigsegv: u8 = 0x0b;

/// The Zig session gdb drives, with why it last stopped.
pub const Target = struct {
    session: *session_api.Session,
    /// Asked between budgets while a continue runs; null runs one budget.
    poll: ?debug_session.Poll = null,
    /// The harness-owned control plane (time-travel design section 3): a
    /// front end that sets it runs `c` and `s` through command + finish and
    /// keeps its poll. Null keeps the legacy budget loop for the no-poll
    /// one-budget contract and the GUI's pump mode (unit 15).
    transport: ?*transport_mod.Transport = null,
    /// The wall `finish` paces against; the front end owns its own.
    wall: transport_mod.Wall,
    last: ?zig_drive.Ended = null,
    /// Pump mode (RA8EMU-1156): a resume runs one budget per pump and
    /// sends no reply while it still runs, so the pump's host (the GUI
    /// loop) keeps painting and serves its other clients between budgets.
    pump: bool = false,
    /// True while a pumped continue has run budgets but not stopped yet.
    pending: bool = false,
    /// Where the run sits in the recorded window: 0 is the newest stop,
    /// and the reverse packets put it further back.
    back: u32 = 0,
    /// Optional mid-run ITM console sink flushed between continue chunks.
    console_sink: ?console.Sink = null,
};

/// Whether `request` is one this file answers.
pub fn handles(request: []const u8) bool {
    if (request.len == 0) return false;
    if (std.mem.startsWith(u8, request, "vCont")) return true;
    if (std.mem.eql(u8, request, "qfThreadInfo") or std.mem.eql(u8, request, "qsThreadInfo")) return true;
    if (std.mem.startsWith(u8, request, "qThreadExtraInfo,")) return true;
    if (std.mem.eql(u8, request, "qC")) return true;
    return switch (request[0]) {
        'b', 'c', 's', '?', 'H', 'T' => true,
        else => false,
    };
}

/// The reply to a run-control or thread request (`handles` says which).
pub fn answer(target: *Target, request: []const u8, out: []u8) Error![]const u8 {
    if (request.len == 0) return out[0..0];
    if (std.mem.eql(u8, request, "vCont?")) return copy(out, vcont_actions);
    if (std.mem.startsWith(u8, request, "vCont;")) return vcont(target, request["vCont;".len..], out);
    if (std.mem.eql(u8, request, "qfThreadInfo")) return copy(out, if (!secondAttached(target))
        "m1"
    else
        "m1,2");
    if (std.mem.eql(u8, request, "qsThreadInfo")) return copy(out, "l");
    if (std.mem.startsWith(u8, request, "qThreadExtraInfo,")) {
        return threadExtraInfo(target, request["qThreadExtraInfo,".len..], out);
    }
    if (std.mem.eql(u8, request, "qC")) return print(out, "QC{d}", .{thread(target)});
    return switch (request[0]) {
        'b' => reverse(target, request, out),
        'c' => resume_(target, .cont, out),
        's' => resume_(target, .step, out),
        '?' => stopReply(target, out),
        'H' => copy(out, if (validSelect(request) and select(target, request[2..])) "OK" else request_error),
        'T' => copy(out, if (alive(target, request[1..])) "OK" else request_error),
        else => out[0..0],
    };
}

/// Only the first action matters: one core runs at a time, and a thread
/// on it selects that core first.
fn vcont(target: *Target, actions: []const u8, out: []u8) Error![]const u8 {
    const first = actions[0 .. std.mem.indexOfScalar(u8, actions, ';') orelse actions.len];
    if (first.len == 0) return copy(out, request_error);
    if (std.mem.indexOfScalar(u8, first, ':')) |colon| {
        if (!select(target, first[colon + 1 ..])) return copy(out, request_error);
    }
    return switch (first[0]) {
        'c', 'C' => resume_(target, .cont, out),
        's', 'S' => resume_(target, .step, out),
        else => copy(out, request_error),
    };
}

/// The reverse packets: `bs` puts the run one recorded stop back, `bc`
/// rewinds to the newest breakpoint or fault behind it in the recorded
/// window, the window's oldest stop when `bc` finds neither (RA8EMU-1170).
/// With a transport plane bound both go through the plane's own jobs, the
/// reverse-continue over the committed log; without one the in-session
/// ring answers, and without a history the reply is the error.
fn findReverseTarget(target: *Target, history: anytype, step: bool) ?u32 {
    const total = history.len();
    if (total == 0) return null;
    var at = std.math.add(u32, target.back, 1) catch return null;
    if (step) return if (at < total) at else null;
    while (at < total) : (at += 1) {
        const frame = history.frame(at) catch break;
        if (frame.tag == 1 or breakAt(target, frame.pc)) break;
    }
    if (at >= total) at = total - 1;
    return if (at > target.back) at else null;
}

fn reverse(target: *Target, request: []const u8, out: []u8) Error![]const u8 {
    const step = std.mem.eql(u8, request, "bs");
    if (!step and !std.mem.eql(u8, request, "bc")) return copy(out, request_error);
    if (target.transport) |plane| return transportReverse(target, plane, step, out);
    const history = target.session.history orelse return copy(out, request_error);
    const at = findReverseTarget(target, history, step) orelse return copy(out, request_error);
    target.session.rewind(target.session.currentCore(), at) catch return copy(out, request_error);
    target.back = at;
    return reply(target, out, sigtrap);
}

/// Whether the selected core has a breakpoint set at `pc`, for a reverse
/// continue looking for where to land.
fn breakAt(target: *Target, pc: u32) bool {
    const machine = target.session.machine(target.session.currentCore()) catch return false;
    return machine.breaks.hit(pc) != null;
}

fn resume_(target: *Target, command: session_api.Run, out: []u8) Error![]const u8 {
    if (target.pump) return pumpResume(target, command, out);
    if (target.transport) |plane| return transportResume(target, plane, command, out);
    var ended = target.session.run(target.session.currentCore(), command) catch return copy(out, request_error);
    while (command == .cont and ended == .count) {
        if (target.console_sink) |sink| sink.flush(target.session);
        const poll = target.poll orelse break;
        if (poll.check(poll.context)) {
            const stopped = target.session.interrupt(
                target.session.currentCore(),
            ) catch return copy(
                out,
                request_error,
            );
            ended = .{ .stop = stopped };
            break;
        }
        ended = target.session.run(target.session.currentCore(), .cont) catch return copy(out, request_error);
    }
    target.last = ended;
    target.back = 0;
    return stopReply(target, out);
}

/// Why the core last stopped, as gdb reads it.
fn stopReply(target: *Target, out: []u8) Error![]const u8 {
    // The read gate (the contract's "reads return busy{state}" while a
    // job moves): a job in flight has not stopped, so the stale last
    // stop stays unspoken and the empty payload answers as pump mode
    // does while it still runs. The busy state itself rides the
    // transport report, where the front ends read it.
    if (target.pending) return out[0..0];
    if (target.transport) |plane| {
        if (plane.busy() != null) return out[0..0];
    }
    const ended = target.last orelse return reply(target, out, sigtrap);
    return switch (ended) {
        .count => reply(target, out, sigtrap),
        .core => reply(target, out, sigsegv),
        .stop => |stop| switch (stop) {
            .watchpoint => |hit| print(out, "T{x:0>2}{s}:{x:0>8};thread:{d};", .{
                sigtrap, watchName(target, hit), hit.address, thread(target),
            }),
            .unit_watch => |index| unitWatchReply(target, index, out),
            .history_start => print(out, "T{x:0>2}replaylog:begin;thread:{d};", .{ sigtrap, thread(target) }),
            .halt_requested => reply(target, out, sigint),
            else => reply(target, out, sigtrap),
        },
    };
}

/// The reverse packets through the session's transport plane: a backward
/// step is the plane's backward `step`, a reverse-continue is the plane's
/// `rcont` job over the committed log, and settling at the log's
/// beginning carries `replaylog:begin` so gdb knows the run sits there.
fn transportReverse(target: *Target, plane: *transport_mod.Transport, step: bool, out: []u8) Error![]const u8 {
    const asked: transport_mod.Command = if (step)
        .{ .step = .{ .core = target.session.currentCore(), .dir = .back } }
    else
        .{ .rcont = {} };
    const ticket = plane.command(asked) catch return copy(out, request_error);
    const ended = plane.finish(ticket, target.wall, transportPoll(target)) catch return copy(out, request_error);
    target.last = ended;
    target.back = 0;
    return stopReply(target, out);
}

fn unitWatchReply(target: *const Target, index: usize, out: []u8) Error![]const u8 {
    const machine = target.session.machine(target.session.currentCore()) catch return reply(target, out, sigtrap);
    if (index >= machine.dwt.comps.len) return reply(target, out, sigtrap);
    const addr = machine.dwt.comps[index];
    const code = machine.dwt.functions[index] & dwt.function_bits.match_mask;
    const tag: []const u8 = switch (code) {
        dwt.match.data_write, 0b1001 => "watch",
        0b0110, dwt.match.data_value_read => "rwatch",
        else => "awatch",
    };
    return print(out, "T{x:0>2}{s}:{x:0>8};thread:{d};", .{ sigtrap, tag, addr, thread(target) });
}

/// gdb names a watch by what it was set to catch, so the kind comes from
/// the table when the watch is still there.
fn watchName(target: *Target, hit: watch_table.Hit) []const u8 {
    const kind = (target.session.watchKind(
        target.session.currentCore(),
        hit.id,
    ) catch null) orelse switch (hit.access) {
        .read => watch_table.Kind.read,
        .write => watch_table.Kind.write,
    };
    return switch (kind) {
        .write => "watch",
        .read => "rwatch",
        .access => "awatch",
    };
}

fn secondAttached(target: *const Target) bool {
    return target.session.machine_desc.hasSecond() and target.session.hasCore(.cpu1);
}

fn validSelect(request: []const u8) bool {
    return request.len > 2 and (request[1] == 'g' or request[1] == 'c');
}

/// On single-core machines, reports CPU0's core name and ISA architecture;
/// dual-core machines keep the empty reply so existing thread labels stand.
fn threadExtraInfo(target: *const Target, text: []const u8, out: []u8) Error![]const u8 {
    if (target.session.machine_desc.hasSecond()) return out[0..0];
    if (!alive(target, text)) return copy(out, request_error);
    const info = target.session.coreInfo(.cpu0) orelse return copy(out, request_error);
    const arch = if (info.profile.v8_1m) "armv8.1-m.main" else "armv8-m.main";
    var label: [64]u8 = undefined;
    const shown = std.fmt.bufPrint(&label, "CPU0 ({s}, {s})", .{ info.name, arch }) catch return Error.NoSpace;
    if (shown.len * 2 > out.len) return Error.NoSpace;
    for (shown, 0..) |byte, i| {
        const hex = std.fmt.hex(byte);
        out[i * 2] = hex[0];
        out[i * 2 + 1] = hex[1];
    }
    return out[0 .. shown.len * 2];
}

/// The selected core's thread id: CPU0 is 1, CPU1 is 2.
fn thread(target: *const Target) u32 {
    return @as(u32, @backingInt(target.session.currentCore())) + 1;
}

/// Thread `0` and `-1` mean any thread, so the selected one stands.
fn anyThread(text: []const u8) bool {
    return std.mem.eql(u8, text, "0") or std.mem.eql(u8, text, "-1");
}

fn parseHexThreadId(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    for (text) |ch| if (!std.ascii.isHex(ch)) return null;
    return std.fmt.parseInt(u32, text, 16) catch null;
}

/// Thread 1 is always there; thread 2 only when the machine has a second core attached.
fn alive(target: *const Target, text: []const u8) bool {
    if (anyThread(text)) return true;
    const id = parseHexThreadId(text) orelse return false;
    return id == 1 or (id == 2 and secondAttached(target));
}

/// Give the session to the core behind thread `text`; false when there is none.
fn select(target: *Target, text: []const u8) bool {
    if (anyThread(text)) return true;
    const id = parseHexThreadId(text) orelse return false;
    const core: session_api.Core = switch (id) {
        1 => .cpu0,
        2 => if (secondAttached(target)) .cpu1 else return false,
        else => return false,
    };
    target.session.switchTo(core) catch return false;
    return true;
}

fn reply(target: *const Target, out: []u8, signal: u8) Error![]const u8 {
    return print(out, "T{x:0>2}thread:{d};", .{ signal, thread(target) });
}

fn print(out: []u8, comptime format: []const u8, args: anytype) Error![]const u8 {
    return std.fmt.bufPrint(out, format, args) catch Error.NoSpace;
}

const copy = packet.copy;
/// The transport path: queue the run as a command and block on `finish`,
/// polling the socket between slices (design section 3's gdb adapter). A
/// poll hit settles as a halt request, so the reply is the same T02 the
/// budget loop produced.
fn transportResume(
    target: *Target,
    plane: *transport_mod.Transport,
    command: session_api.Run,
    out: []u8,
) Error![]const u8 {
    const asked: transport_mod.Command = switch (command) {
        .cont => .{ .cont = .{} },
        .step => .{ .step = .{ .core = target.session.currentCore() } },
        else => return copy(out, request_error),
    };
    const ticket = plane.command(asked) catch return copy(out, request_error);
    const ended = plane.finish(ticket, target.wall, transportPoll(target)) catch return copy(out, request_error);
    target.last = ended;
    target.back = 0;
    return stopReply(target, out);
}

/// The transport's poll, answering the same check the budget loop asked.
fn transportPoll(target: *Target) ?transport_mod.Poll {
    if (target.poll == null) return null;
    return .{ .context = target, .pollFn = gdbPoll };
}

fn gdbPoll(context: *anyopaque) bool {
    const target: *Target = @ptrCast(@alignCast(context));
    const poll = target.poll orelse return false;
    return poll.check(poll.context);
}

/// A pumped resume: one budget now, and the stop reply only once the run
/// has ended. gdb waits for the stop reply, so an empty payload here means
/// "nothing to send this frame" and the pump sends nothing.
fn pumpResume(target: *Target, command: session_api.Run, out: []u8) Error![]const u8 {
    if (target.pending) return out[0..0];
    const ended = target.session.run(target.session.currentCore(), command) catch return copy(out, request_error);
    if (command == .cont and ended == .count) {
        target.pending = true;
        return out[0..0];
    }
    target.last = ended;
    target.back = 0;
    return stopReply(target, out);
}

/// Keep a pumped continue going: one more budget, an interrupt check, and
/// the stop reply once the run ends. Empty payload while still running.
pub fn pumpTick(target: *Target, out: []u8) Error![]const u8 {
    if (!target.pending) return out[0..0];
    const ended = target.session.run(target.session.currentCore(), .cont) catch {
        target.pending = false;
        return copy(out, request_error);
    };
    if (ended == .count) {
        const poll = target.poll orelse return out[0..0];
        if (poll.check(poll.context)) {
            const stopped = target.session.interrupt(
                target.session.currentCore(),
            ) catch return copy(
                out,
                request_error,
            );
            target.pending = false;
            target.last = .{ .stop = stopped };
            target.back = 0;
            return stopReply(target, out);
        }
        return out[0..0];
    }
    target.pending = false;
    target.last = ended;
    target.back = 0;
    return stopReply(target, out);
}

test "one thread: thread queries and selecting any other thread" {
    var memory = ram();
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    var api_session: session_api.Session = .{ .live = session };
    var target: Target = .{ .session = &api_session, .wall = legacyWall() };
    try expectReply(&target, "qfThreadInfo", "m1");
    try expectReply(&target, "qsThreadInfo", "l");
    try expectReply(&target, "qC", "QC1");
    try expectReply(&target, "Hg1", "OK");
    try expectReply(&target, "Hg0", "OK");
    try expectReply(&target, "Hg2", "E00");
    try expectReply(&target, "T2", "E00");
    try expectReply(&target, "vCont?", "vCont;c;C;s;S");
    try expectReply(&target, "?", "T05thread:1;");
}

test "GDB capabilities omit reverse when the active transport has no history bridge" {
    var memory = ram();
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    var live: session_api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    var plane: transport_mod.Transport = .{ .session = &live };
    var target: Target = .{ .session = &live, .transport = &plane, .wall = legacyWall() };
    const stub: rsp_dispatch.Dispatch = .{ .zig = &target };
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(
        "PacketSize=1000;qXfer:features:read+;qXfer:memory-map:read+;QStartNoAckMode+;vContSupported+",
        try stub.answer("qSupported", &out),
    );
    try expectReply(&target, "s", "T05thread:1;");
    const before = cpu.regs.pc;
    try expectReply(&target, "bs", "E00");
    try std.testing.expectEqual(before, cpu.regs.pc);
}

test "with CPU1 attached it is thread 2, and selecting it moves g, s and ?" {
    var memory0 = ram();
    var cpu0: CpuType = .{ .bus = memory0.view() };
    try cpu0.reset(0);
    var memory1 = ram();
    var cpu1: CpuType = .{ .bus = memory1.view() };
    try cpu1.reset(0);
    var machine0 = ra8_session.stop_machine.Machine{};
    var machine1 = ra8_session.stop_machine.Machine{};
    const session: ZigSession = .{
        .core = .{ .cpu = &cpu0 },
        .machine = &machine0,
        .budget = 100,
        .other = .{ .core = .{ .cpu = &cpu1 }, .machine = &machine1 },
    };
    var api_session: session_api.Session = .{ .live = session };
    var target: Target = .{ .session = &api_session, .wall = legacyWall() };
    try expectReply(&target, "qfThreadInfo", "m1,2");
    try expectReply(&target, "T2", "OK");
    try expectReply(&target, "T3", "E00");
    try expectReply(&target, "Hg2", "OK");
    try expectReply(&target, "qC", "QC2");
    try std.testing.expectEqual(@as(u8, 1), api_session.live.index);
    try expectReply(&target, "s", "T05thread:2;");
    try std.testing.expectEqual(@as(u32, 0x0A), cpu1.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x08), cpu0.regs.pc);
    try expectReply(&target, "vCont;s:1", "T05thread:1;");
    try std.testing.expectEqual(@as(u32, 0x0A), cpu0.regs.pc);
    try expectReply(&target, "Hg0", "OK");
    try expectReply(&target, "qC", "QC1");
}

test "s steps one instruction, c stops on a break and then on the core's fault" {
    var memory = ram();
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    _ = try machine.addBreak(.{ .address = 0x0E });
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    var api_session: session_api.Session = .{ .live = session };
    var target: Target = .{ .session = &api_session, .wall = legacyWall() };
    try expectReply(&target, "s", "T05thread:1;");
    try std.testing.expectEqual(@as(u32, 0x0A), cpu.regs.pc);
    try expectReply(&target, "vCont;c:1", "T05thread:1;");
    try std.testing.expectEqual(@as(u32, 0x0E), cpu.regs.pc);
    try expectReply(&target, "c", "T0bthread:1;");
    try expectReply(&target, "?", "T0bthread:1;");
}

test "an interrupt from the poll stops a continue with SIGINT" {
    var memory = ram();
    // 0x08 e7fe b . : a loop that never stops on its own
    memory.bytes[8] = 0xFE;
    memory.bytes[9] = 0xE7;
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 50 };
    const Interrupt = struct {
        asked: u32 = 0,
        fn check(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked += 1;
            return self.asked == 3;
        }
    };
    var interrupt: Interrupt = .{};
    var api_session: session_api.Session = .{ .live = session };
    var target: Target = .{
        .session = &api_session,
        .poll = .{ .context = &interrupt, .check = Interrupt.check },
        .wall = legacyWall(),
    };
    try expectReply(&target, "c", "T02thread:1;");
    try std.testing.expectEqual(@as(u32, 3), interrupt.asked);
    try std.testing.expectEqual(@as(u32, 0x08), cpu.regs.pc);
}

test "a continue through the transport answers the same stop replies" {
    var memory = ram();
    // 0x08 e7fe b . : a loop that never stops on its own
    memory.bytes[8] = 0xFE;
    memory.bytes[9] = 0xE7;
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 50 };
    const Interrupt = struct {
        asked: u32 = 0,
        fn check(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked += 1;
            return self.asked == 3;
        }
    };
    var interrupt: Interrupt = .{};
    var api_session: session_api.Session = .{ .live = session };
    var plane: transport_mod.Transport = .{ .session = &api_session };
    const Wall = struct {
        ns: u64 = 0,
        fn now(context: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.ns += 1_000_000;
            return self.ns;
        }
    };
    var fake_wall: Wall = .{};
    var target: Target = .{
        .session = &api_session,
        .poll = .{ .context = &interrupt, .check = Interrupt.check },
        .transport = &plane,
        .wall = .{ .context = &fake_wall, .nowFn = Wall.now },
    };
    try expectReply(&target, "c", "T02thread:1;");
    try std.testing.expectEqual(@as(u32, 3), interrupt.asked);
    try std.testing.expectEqual(@as(u32, 0x08), cpu.regs.pc);
    try std.testing.expectEqual(transport_mod.Phase.halted, plane.report().phase);
}

test "reads stay quiet and core reads refuse while a transport job moves" {
    var memory = ram();
    // 0x08 e7fe b . : a loop that never stops on its own
    memory.bytes[8] = 0xFE;
    memory.bytes[9] = 0xE7;
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 50 };
    var api_session: session_api.Session = .{ .live = session };
    var plane: transport_mod.Transport = .{ .session = &api_session };
    const Wall = struct {
        ns: u64 = 0,
        fn now(context: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.ns += 1_000_000;
            return self.ns;
        }
    };
    var fake_wall: Wall = .{};
    const wall: transport_mod.Wall = .{ .context = &fake_wall, .nowFn = Wall.now };
    const Poll = struct {
        asked: u32 = 0,
        fn hit(context: *anyopaque) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.asked += 1;
            return self.asked == 3;
        }
    };
    var interrupt: Poll = .{};
    var target: Target = .{ .session = &api_session, .transport = &plane, .wall = wall };
    const stub = rsp_dispatch.Dispatch{ .zig = &target };

    // Queue a continue and drive one slice, so the job is moving.
    const ticket = try plane.command(.{ .cont = .{} });
    var pumped: u32 = 0;
    while (plane.busy() == null and pumped < 4) : (pumped += 1) {
        _ = try plane.pump(wall, fake_wall.ns + 10_000_000);
    }
    try std.testing.expect(plane.busy() != null);

    // The stale stop stays unspoken and core reads refuse mid-run.
    try expectReply(&target, "?", "");
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings("E00", try stub.answer("pf", &out));
    try std.testing.expectEqualStrings("E01", try stub.answer("m8,4", &out));

    // The run ends through its poll and reads answer from the stop again.
    target.last = try plane.finish(ticket, wall, .{ .context = &interrupt, .pollFn = Poll.hit });
    target.back = 0;
    try expectReply(&target, "?", "T02thread:1;");
    try std.testing.expectEqualStrings("08000000", try stub.answer("pf", &out));
}

test "Dispatch with a Zig session reads the Zig core's registers and memory" {
    var memory = ram();
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    var api_session: session_api.Session = .{ .live = session };
    var target: Target = .{ .session = &api_session, .wall = legacyWall() };
    const stub = rsp_dispatch.Dispatch{ .zig = &target };
    var out: [512]u8 = undefined;
    try std.testing.expectEqualStrings("08000000", try stub.answer("pf", &out));
    try std.testing.expectEqualStrings("40000000", try stub.answer("pd", &out));
    try std.testing.expectEqualStrings("00bfaff3", try stub.answer("m8,4", &out));
    try std.testing.expectEqualStrings("T05thread:1;", try stub.answer("s", &out));
    try std.testing.expectEqualStrings("0a000000", try stub.answer("pf", &out));
    try std.testing.expectEqualStrings("OK", try stub.answer("Z0,e,2", &out));
    try std.testing.expectEqualStrings("T05thread:1;", try stub.answer("c", &out));
    try std.testing.expectEqualStrings("0e000000", try stub.answer("pf", &out));
}

test "the reverse packets walk the recorded window (RA8EMU-1170)" {
    var opened = try ra8_session.harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = "tests/fixtures/dfu/dfu_bootloader.elf",
        .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops),
    });
    defer opened.deinit();
    const session = opened.session();
    var target: Target = .{ .session = session, .wall = legacyWall() };

    var pcs: [4]u32 = undefined;
    for (0..4) |i| {
        _ = try session.run(.cpu0, .step);
        pcs[i] = session.live.core.cpu.regs.pc;
    }

    // A reverse step lands where the previous stop was, then one further back.
    try expectReply(&target, "bs", "T05thread:1;");
    try std.testing.expectEqual(pcs[2], session.live.core.cpu.regs.pc);
    try expectReply(&target, "bs", "T05thread:1;");
    try std.testing.expectEqual(pcs[1], session.live.core.cpu.regs.pc);

    // Reverse-continue with no breakpoints or faults behind stops at the
    // window's oldest frame.
    try expectReply(&target, "bc", "T05thread:1;");
    try std.testing.expectEqual(pcs[0], session.live.core.cpu.regs.pc);

    // Nothing recorded behind the oldest: the error says so.
    try expectReply(&target, "bs", "E00");
    try expectReply(&target, "bc", "E00");
}

test "reverse-continue stops at a breakpoint in the recorded window (RA8EMU-1170)" {
    var opened = try ra8_session.harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = "tests/fixtures/dfu/dfu_bootloader.elf",
        .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops),
    });
    defer opened.deinit();
    const session = opened.session();
    var target: Target = .{ .session = session, .wall = legacyWall() };

    var pcs: [4]u32 = undefined;
    for (0..4) |i| {
        _ = try session.run(.cpu0, .step);
        pcs[i] = session.live.core.cpu.regs.pc;
    }

    // A break at the second recorded stop: reverse-continue from the newest
    // lands there, not at the window's oldest.
    _ = try session.setBreakpoint(.cpu0, .{ .address = pcs[1] });
    try expectReply(&target, "bc", "T05thread:1;");
    try std.testing.expectEqual(pcs[1], session.live.core.cpu.regs.pc);
}

test "GDB register and memory writes route through Session choke point" {
    const gpa = std.testing.allocator;
    var opened = try ra8_session.harness.open(gpa, std.testing.io, .{
        .elf_path = "tests/fixtures/dfu/dfu_bootloader.elf",
        .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops),
    });
    defer opened.deinit();
    const session = opened.session();
    var target: Target = .{ .session = session, .wall = legacyWall() };
    const stub = rsp_dispatch.Dispatch{ .zig = &target };
    var out: [512]u8 = undefined;

    var graph = try ra8_session.history_branch.BranchGraph.init(gpa);
    defer graph.deinit();
    var router = ra8_session.history_fork_router.ForkRouter.init(gpa, &graph);
    defer router.deinit();
    session.fork_router = &router;

    var end = graph.get(0).?.recorded_end;
    end.r = 10;
    try graph.insertNode(.{
        .id = 0,
        .parent = 0,
        .fork_at = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
        .reason = .base,
        .recorded_end = end,
    });

    // 1. GDB register write in the past requires confirmation and is refused with E00
    try std.testing.expectEqualStrings("E00", try stub.answer("P3=78563412", &out));
    try std.testing.expect(session.forkPending() != null);

    // Confirm the fork: executes fork, advances active branch, and applies register write
    try session.confirmFork();
    try std.testing.expect(session.forkPending() == null);
    try std.testing.expectEqual(@as(u32, 1), router.active_line);

    // Reading r3 now returns the value applied upon confirmation
    try std.testing.expectEqualStrings("78563412", try stub.answer("p3", &out));
}

/// A wall the legacy (no-transport) targets can carry: one millisecond per
/// read, never actually read by the budget loop it replaces.
var legacy_wall_ns: u64 = 0;
fn legacyWallNow(context: *anyopaque) u64 {
    _ = context;
    legacy_wall_ns += 1_000_000;
    return legacy_wall_ns;
}
fn legacyWall() transport_mod.Wall {
    return .{ .context = &legacy_wall_ns, .nowFn = legacyWallNow };
}

/// 64 bytes of RAM at address 0, the vector table first.
const Ram = struct {
    bytes: [64]u8,

    fn view(self: *Ram) cpu_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) cpu_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return cpu_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) cpu_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + from.len > self.bytes.len) return cpu_bus.Error.Unmapped;
        @memcpy(self.bytes[address..][0..from.len], from);
    }
};

// sp 0x40, reset 0x09 ; 0x08 bf00 nop ; 0x0A f3af 8000 nop.w ; 0x0E bf00 nop ; 0x10 ba80 (unallocated)
fn ram() Ram {
    var r: Ram = .{ .bytes = @as([64]u8, @splat(0)) };
    const image = [_]u8{
        0x40, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00,
        0x00, 0xBF, 0xAF, 0xF3, 0x00, 0x80, 0x00, 0xBF,
        0x80, 0xBA,
    };
    @memcpy(r.bytes[0..image.len], &image);
    return r;
}

fn expectReply(target: *Target, request: []const u8, want: []const u8) !void {
    var out: [64]u8 = undefined;
    try std.testing.expectEqualStrings(want, try answer(target, request, &out));
}

test "RSP thread parsing rejects non-hex signs/underscores, empty requests, and reverse overflow" {
    var memory = ram();
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    var api_session: session_api.Session = .{ .live = session };
    var target: Target = .{ .session = &api_session, .wall = legacyWall(), .back = std.math.maxInt(u32) };
    var out: [64]u8 = undefined;

    try std.testing.expectEqualStrings("", try answer(&target, "", &out));
    try std.testing.expectEqualStrings("E00", try answer(&target, "Hg+1", &out));
    try std.testing.expectEqualStrings("E00", try answer(&target, "Hg0_1", &out));
    try std.testing.expectEqualStrings("E00", try answer(&target, "T+1", &out));
    try std.testing.expectEqualStrings("E00", try answer(&target, "vCont;c:+1", &out));
    try std.testing.expectEqualStrings("E00", try answer(&target, "bs", &out));
}

test "stopReply emits replaylog:begin for history_start and watch/rwatch/awatch for unit_watch" {
    var memory = ram();
    var cpu: CpuType = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = ra8_session.stop_machine.Machine{};
    machine.dwt.trcena = true;
    machine.dwt.comps[0] = 0x2200_0040;
    machine.dwt.functions[0] = dwt.match.data_write | (dwt.function_bits.action_debug << dwt.function_bits.action_shift);
    machine.dwt.comps[1] = 0x2200_0044;
    machine.dwt.functions[1] = 0b0110 | (dwt.function_bits.action_debug << dwt.function_bits.action_shift);
    machine.dwt.comps[2] = 0x2200_0048;
    machine.dwt.functions[2] = dwt.match.data | (dwt.function_bits.action_debug << dwt.function_bits.action_shift);
    const session: ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    var api_session: session_api.Session = .{ .live = session };
    var target: Target = .{ .session = &api_session, .wall = legacyWall() };

    target.last = .{ .stop = .history_start };
    try expectReply(&target, "?", "T05replaylog:begin;thread:1;");
    target.last = .{ .stop = .{ .unit_watch = 0 } };
    try expectReply(&target, "?", "T05watch:22000040;thread:1;");
    target.last = .{ .stop = .{ .unit_watch = 1 } };
    try expectReply(&target, "?", "T05rwatch:22000044;thread:1;");
    target.last = .{ .stop = .{ .unit_watch = 2 } };
    try expectReply(&target, "?", "T05awatch:22000048;thread:1;");
}
