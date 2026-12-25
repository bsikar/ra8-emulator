//! Core-addressed debugger operations shared by script, GDB and embedders.
const std = @import("std");

const async_traffic = @import("history/async_traffic.zig");
const board_faults = @import("board/faults/faults.zig");
const BoardTick = @import("ra8_chip").core.tick.Tick;
const breakpoint = @import("breakpoint.zig");
const chip = @import("ra8_chip");
pub const Core = @import("event/stream.zig").Core;
const core_view = @import("core_view.zig");
const device_metrics = @import("device_metrics.zig");
const endpoint = @import("ra8_components").endpoint;
const event_sources = @import("event/sources.zig");
pub const EventStream = @import("event/stream.zig").Stream;
const fault_spec = @import("ra8_components").fault.spec;
const gt911 = @import("ra8_components").gt911;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const history_async = @import("history/async_queue.zig");
const history_mod = @import("history.zig");
const history_nav_index = @import("history/nav_index.zig");
const history_position = @import("history/position.zig");
const history_recorder = @import("history/recorder.zig");
const history_root = @import("history/root.zig");
const input_script = @import("ra8_components").input_script;
const itm = @import("ra8_chip").periph.itm;
const labels = @import("labels.zig");
const prefetch_api = @import("history/prefetch.zig");
const ra8_board = @import("ra8_board");
const replay_feeder = @import("history/replay_feeder.zig");
const session_attachments = @import("attachments.zig");
const session_control = @import("control.zig");
const session_display = @import("display.zig");
const session_fork = @import("fork.zig");
const session_input = @import("input.zig");
const session_line = @import("line.zig");
const session_points = @import("points.zig");
const session_search = @import("search.zig");
const session_smooth_rewind = @import("smooth_rewind.zig");
const session_speed = @import("speed.zig");
const session_window = @import("window.zig");
const stop_machine = @import("stop_machine.zig");
const stream = @import("event/stream.zig");
const tap_part = @import("tap_part.zig");
const test_ra8_components = @import("ra8_components");
const test_widget_tree = @import("widget_tree.zig");
const TimeBase = @import("ra8_chip").periph.timebase.TimeBase;
const watch_table = @import("watch/table.zig");
const window_engine = @import("history/window_engine.zig");
const write_undo = @import("write_undo.zig");
const zig_drive = @import("zig/drive.zig");
const zig_session = @import("zig/session.zig");

pub const Error = error{
    CoreNotAttached,
    NoLoader,
    NoInput,
    NoFaults,
    NoPlugs,
    NoTime,
    TooManySubscribers,
    NoHistory,
    UnsupportedRegister,
};
pub const Machine = chip.core.machine.Machine;
pub const CoreInfo = chip.core.machine.Core;
pub const Run = zig_session.Command;
pub const Ended = zig_drive.Ended;
pub const BreakId = @import("breaks/table.zig").Id;

pub const WatchId = watch_table.Id;
pub const Register = core_view.Cortex;
pub const Button = input_script.Button;
pub const Frame = session_display.Frame;
pub const Display = session_display.Display;
pub const Widget = @import("widget_tree.zig").Widget;

pub const TapPart = tap_part.Part;
pub const Position = history_position.Position;
pub const AsyncSource = history_async.Source;
pub const AsyncQueue = history_async.AsyncQueue;
pub const OverflowState = history_async.OverflowState;
pub const DiscardReport = history_async.DiscardReport;
pub const Loader = struct {
    context: *anyopaque,
    loadFn: *const fn (*anyopaque, Core, []const u8) anyerror!void,
};
/// Puts the catalog part `name` on `at`, or clears it when null (RA8EMU-212); the board plugs.
pub const PlugHook = struct {
    context: *anyopaque,
    plugFn: *const fn (*anyopaque, endpoint.Endpoint, ?[]const u8) anyerror!void,
};
pub const NetHook = session_fork.NetHook;
pub const ConsoleHook = session_fork.ConsoleHook;
pub const CameraHook = session_fork.CameraHook;
pub const GraphSink = session_fork.GraphSink;
pub const Endpoint = endpoint.Endpoint;
pub const FaultMode = fault_spec.Mode;
pub const SpeedHook = session_speed.Hook;
pub const History = history_mod.History;
pub const EventClock = struct { context: *anyopaque, nowFn: *const fn (*anyopaque) u64 };
pub const Event = @import("event/stream.zig").Event;

const BoardRun = struct { tick: BoardTick, guest: Guest };
pub const Session = struct {
    live: zig_session.ZigSession,
    labels: labels.Map = .{},
    machine_desc: *const Machine = &chip.core.machine.catalog.ra8d2,
    metrics: ?device_metrics.Hook = null,
    time_base: ?*const TimeBase = null,
    event_clock: ?EventClock = null,
    grid: ?*const chip.core.scheduler.State = null,
    loader: ?Loader = null,
    input_script: ?*input_script.Script = null,
    board_ticks: [2]?BoardRun = .{ null, null },
    display: ?session_display.Display = null,
    /// Sets or clears a fault mode on a board part on an endpoint (RA8EMU-520).
    faults: ?*board_faults.Faults = null,
    plugs: ?PlugHook = null,
    speed: ?SpeedHook = null,
    widget_tree_addresses: [2]?u32 = .{ null, null },
    event_stream: EventStream = .{},
    event_sources: event_sources.Sources = .{},
    /// The rewind history (RA8EMU-1170), when the harness attached one.
    history: ?*history_mod.History = null,
    window: ?*window_engine.ReverseWindow = null,
    window_driver: ?session_window.Driver = null,
    fork_router: ?*session_fork.ForkRouter = null,
    image_identity: [2]?[16]u8 = .{ null, null },
    root: ?*const history_root.Root = null,
    graph_sink: ?GraphSink = null,
    /// Opens a new history when a different image loads (new_history.zig).
    new_history: ?session_fork.fork_types.NewHistoryHook = null,
    net_hook: ?NetHook = null,
    console_hook: ?ConsoleHook = null,
    camera_hook: ?CameraHook = null,
    persistent_recorder: ?*history_recorder.Recorder = null,
    async_traffic: async_traffic.AsyncTraffic = .{},
    replay_feeder: ?replay_feeder.ReplayFeeder = null,
    smooth_rewind: ?*session_smooth_rewind.SmoothRewindEngine = null,
    nav_index: ?*history_nav_index.NavIndex = null,
    /// Set while a job replays recorded history (RA8EMU-1196): the
    /// machine's states are the past's, not new stops, so the history
    /// ring records nothing while it holds.
    replaying: bool = false,
    /// Set while a virtual-time advance drives continuous slices.
    advancing: bool = false,
    /// Set while forward play/continue drives budget-sliced transport steps.
    streaming_slice: bool = false,
    /// The first replay determinism error, until a run slice reports it.
    replay_failure: ?stop_machine.ReplayFailure = null,
    prefetch_pool: ?*prefetch_api.Prefetch = null,
    state_epoch: u64 = 0,
    pub const deviceMetrics = @import("device_metrics.zig").read;

    pub const attachLoader = session_attachments.attachLoader;
    pub const attachTimeBase = session_attachments.attachTimeBase;
    pub const attachEventClock = session_attachments.attachEventClock;
    pub fn bumpEpoch(self: *Session) u64 {
        self.state_epoch += 1;
        return self.state_epoch;
    }
    pub fn now(self: *const Session) Error!u64 {
        const time = self.time_base orelse return Error.NoTime;
        return time.nowAfter(if (self.grid) |grid| grid.stretch.carry else 0);
    }
    pub const attachInputScript = session_attachments.attachInputScript;
    pub const attachBoard = session_attachments.attachBoard;
    pub const attachDisplay = session_attachments.attachDisplay;
    pub const attachFaults = session_attachments.attachFaults;
    pub const attachForkRouter = session_attachments.attachForkRouter;
    pub const attachGraphSink = session_attachments.attachGraphSink;
    pub const attachNewHistory = session_attachments.attachNewHistory;
    pub const attachRoot = session_attachments.attachRoot;
    pub const setReplaying = session_fork.setReplaying;
    pub const failReplay = session_fork.failReplay;
    pub const outputMuted = session_fork.outputMuted;
    pub const attachImageIdentity = session_attachments.attachImageIdentity;
    pub const attachNet = session_attachments.attachNet;
    pub const attachConsole = session_attachments.attachConsole;
    pub const attachCamera = session_attachments.attachCamera;
    pub const attachPersistentRecorder = session_attachments.attachPersistentRecorder;
    pub const attachAsyncQueue = session_attachments.attachAsyncQueue;
    pub fn injectAsync(self: *Session, source: history_async.Source, now_ns: u64, data: []const u8) anyerror!void {
        return async_traffic.inject(self, source, now_ns, data);
    }
    pub fn asyncOverflow(self: *const Session) ?history_async.OverflowState {
        if (self.async_traffic.queue) |*q| return q.overflowState();
        return null;
    }
    pub fn lastDiscardReport(self: *const Session) ?history_async.DiscardReport {
        return self.async_traffic.last_discard_report;
    }
    pub const comparePositions = session_fork.comparePositions;
    pub const loadReplayInterventions = session_fork.loadReplayInterventions;
    pub const currentPosition = session_fork.currentPosition;
    pub const notePosition = session_fork.notePosition;
    /// Puts the run's scheduler position on the active line (after a restore).
    pub const stampLine = session_line.stampLine;
    pub const switchLine = session_line.switchLine;
    pub const attachSmoothRewind = session_smooth_rewind.attachSmoothRewind;
    pub const startSmoothRewind = session_smooth_rewind.startSmoothRewind;
    pub const tickSmoothRewind = session_smooth_rewind.tickSmoothRewind;
    pub const pauseSmoothRewind = session_smooth_rewind.pauseSmoothRewind;
    pub const currentRewindFrame = session_smooth_rewind.currentRewindFrame;
    pub const setRewindSpeed = session_smooth_rewind.setRewindSpeed;
    pub const forkPending = session_fork.forkPending;
    pub const confirmFork = session_fork.confirmFork;
    pub const cancelFork = session_fork.cancelFork;
    pub const consoleInput = session_fork.consoleInput;
    pub const changeCamera = session_fork.changeCamera;
    pub const skipBkpt = session_fork.skipBkpt;
    /// Frees what replay holds for this session (the feeder); its owner
    /// calls this at teardown.
    pub const releaseReplay = replay_feeder.release;
    /// Put the part on `at` into `mode` from now on, mid-run included.
    pub const setFault = session_fork.setFault;
    /// Let the part on `at` behave like the part again.
    pub const clearFault = session_fork.clearFault;

    pub const attachPlugs = session_attachments.attachPlugs;
    pub fn plug(self: *Session, core: Core, at: Endpoint, name: []const u8) anyerror!void {
        return session_fork.plug(self, core, at, name);
    }
    pub fn unplug(self: *Session, core: Core, at: Endpoint) anyerror!void {
        return session_fork.unplug(self, core, at);
    }
    pub fn waitSettled(self: *Session, timeout_ns: u64) anyerror!void {
        return session_control.waitSettled(self, timeout_ns);
    }
    pub fn frame(self: *Session, allocator: std.mem.Allocator) anyerror!Frame {
        return session_control.frame(self, allocator);
    }

    /// Load image bytes through the board-specific loader, then publish it.
    pub fn load(self: *Session, core: Core, image: []const u8) anyerror!void {
        return session_fork.load(self, core, image);
    }

    /// Read the latest visible widget snapshot published by ra8_widget.
    pub fn widgets(self: *Session, allocator: std.mem.Allocator, core: Core) anyerror![]Widget {
        return session_input.widgets(self, allocator, core);
    }

    /// Tap the center of the uniquely named widget at virtual time `at_ns`.
    pub const tapWidget = session_input.tapWidget;

    /// Tap one part (cell, row, pager control, point) of a named widget.
    pub const tapWidgetPart = session_input.tapWidgetPart;

    /// Queue a panel-pixel tap for virtual board time `at_ns`.
    pub const tap = session_input.tap;

    /// Queue a swipe; intermediate reports use the input script's cadence.
    pub const swipe = session_input.swipe;

    /// Queue repeated contact reports for a virtual-time long press.
    pub fn longpress(self: *Session, core: Core, at_ns: u64, point: gt911.Contact, duration_ns: u64) anyerror!void {
        return session_input.longpress(self, core, at_ns, point, duration_ns);
    }

    /// Queue an active-low board button press (released by the shared script).
    pub fn button(self: *Session, core: Core, at_ns: u64, which: Button) anyerror!void {
        return session_input.button(self, core, at_ns, which);
    }

    pub fn run(self: *Session, core: Core, command: Run) anyerror!Ended {
        return session_fork.run(self, core, command);
    }
    pub fn step(self: *Session, core: Core) anyerror!Ended {
        return self.run(core, .step);
    }
    pub const continueRun = @import("run_slice.zig").continueRun;

    pub const rewind = session_window.rewind;
    pub const stepBack = session_window.stepBack;
    pub const reverseContinue = session_window.reverseContinue;
    pub const attachWindow = session_window.attachWindow;
    pub const attachWindowDriver = session_window.attachWindowDriver;
    pub const dropWindow = session_window.dropWindow;
    pub const replantWindow = session_window.replantWindow;
    pub const windowStatus = session_window.windowStatus;
    pub fn interrupt(self: *Session, core: Core) anyerror!stop_machine.Stop {
        return session_control.interrupt(self, core);
    }
    pub fn pause(self: *Session, core: Core) anyerror!void {
        return session_control.pause(self, core);
    }

    pub fn setSpeed(self: *Session, core: Core, factor: ?f64) anyerror!void {
        return session_speed.setSpeed(self, core, factor);
    }

    pub fn setRunBudget(self: *Session, core: Core, instructions: u64) anyerror!void {
        return session_speed.setRunBudget(self, core, instructions);
    }

    pub fn register(self: *Session, core: Core, which: Register) anyerror!u32 {
        try session_control.checkRegister(self, core, which);
        return (try self.view(core)).register(which);
    }

    pub fn setRegister(self: *Session, core: Core, which: Register, value: u32) anyerror!void {
        return session_fork.setRegister(self, core, which, value);
    }

    pub fn read(self: *Session, core: Core, address: u32, into: []u8) anyerror!void {
        try (try self.view(core)).read(address, into);
    }
    pub const undoWrite = write_undo.undoWrite;
    pub const resetImage = write_undo.resetImage;
    pub fn write(self: *Session, core: Core, address: u32, bytes: []const u8) anyerror!void {
        return session_fork.write(self, core, address, bytes);
    }
    const RemovedPoint = session_points.RemovedPoint;
    pub fn setBreakpoint(self: *Session, core: Core, point: breakpoint.Break) anyerror!BreakId {
        return session_points.setBreakpoint(self, core, point);
    }
    pub fn setWatchpoint(self: *Session, core: Core, point: watch_table.Watch) anyerror!WatchId {
        return session_points.setWatchpoint(self, core, point);
    }
    pub fn clearBreakpoint(self: *Session, core: Core, id: BreakId) anyerror!void {
        return session_points.clearBreakpoint(self, core, id);
    }
    pub fn clearWatchpoint(self: *Session, core: Core, id: WatchId) anyerror!void {
        return session_points.clearWatchpoint(self, core, id);
    }
    pub fn removePoint(self: *Session, core: Core, id: u32) anyerror!RemovedPoint {
        return session_points.removePoint(self, core, id);
    }
    pub fn breakpointExists(self: *Session, core: Core, id: BreakId) anyerror!bool {
        return session_points.breakpointExists(self, core, id);
    }
    pub fn watchKind(self: *Session, core: Core, id: WatchId) anyerror!?watch_table.Kind {
        return session_points.watchKind(self, core, id);
    }
    pub const matchingWatch = session_points.matchingWatch;
    pub const hasArmedWriteWatch = session_points.hasArmedWriteWatch;
    pub const attachPrefetch = session_search.attachPrefetch;
    pub const prefetch = session_search.prefetch;
    pub const prefetchCancel = session_search.prefetchCancel;
    pub const reverseWatch = session_search.reverseWatch;

    pub fn hasCore(self: *const Session, core: Core) bool {
        return @backingInt(core) == self.live.index or self.live.other != null;
    }
    pub fn coreInfo(self: *const Session, core: Core) ?chip.core.machine.Core {
        return if (self.hasCore(core)) self.machine_desc.core(@fromBackingInt(@intCast(@backingInt(core)))) else null;
    }
    pub fn currentCore(self: *const Session) Core {
        return @fromBackingInt(@intCast(self.live.index));
    }
    pub fn switchTo(self: *Session, core: Core) anyerror!void {
        try self.select(core);
    }
    pub fn view(self: *Session, core: Core) anyerror!core_view.View {
        if (@backingInt(core) == self.live.index) return self.live.view();
        const other = self.live.other orelse return Error.CoreNotAttached;
        return .{ .zig = other.core };
    }

    pub fn store(self: *Session) ?*chip.core.cpu.memory.store.Store {
        return if (self.live.store()) |s| s else if (self.history) |h| h.files.store else null;
    }

    pub fn machine(self: *Session, core: Core) anyerror!*stop_machine.Machine {
        if (@backingInt(core) == self.live.index) return self.live.machine;
        return (self.live.other orelse return Error.CoreNotAttached).machine;
    }
    pub fn itmPort(self: *Session, core: Core) anyerror!*itm.Itm {
        return session_control.itmPort(self, core);
    }
    pub fn flushItm(self: *Session, core: Core, out: anytype, final: bool) anyerror!void {
        return session_control.flushItm(self, core, out, final);
    }

    pub fn subscribe(self: *Session) Error!usize {
        return session_control.subscribe(self);
    }
    pub fn unsubscribe(self: *Session, id: usize) void {
        session_control.unsubscribe(self, id);
    }
    pub fn pollEvents(self: *Session, id: usize, out: []Event) ?stream.Read {
        return session_control.pollEvents(self, id, out);
    }
    pub fn select(self: *Session, core: Core) anyerror!void {
        return self.live.switchTo(@backingInt(core));
    }
    pub fn dirty(self: *Session) void {
        session_control.dirty(self);
    }

    /// Publish a board observation into bounded subscriber queues.
    pub fn publish(self: *Session, event: Event) void {
        session_control.publish(self, event);
    }
};

test "grid strict register memory unit and point reads preserve the selected core" {
    var memory0 = Ram.init();
    var memory1 = Ram.init();
    var cpu0: Cpu = .{ .bus = memory0.view() };
    var cpu1: Cpu = .{ .bus = memory1.view() };
    try cpu0.reset(0);
    try cpu1.reset(0);
    var m0: test_Machine = .{};
    var m1: test_Machine = .{};
    var session: api.Session = .{ .live = .{
        .core = .{ .cpu = &cpu0 },
        .machine = &m0,
        .budget = 17,
        .other = .{ .core = .{ .cpu = &cpu1 }, .machine = &m1, .budget = 31 },
    } };
    const point = try session.setBreakpoint(.cpu1, .{ .address = 14 });
    const watch = try session.setWatchpoint(.cpu1, .{ .first = 32, .last = 35, .kind = .write });
    try session.switchTo(.cpu0);
    _ = try session.register(.cpu1, .pc);
    var bytes: [2]u8 = undefined;
    try session.read(.cpu1, 8, &bytes);
    _ = try session.view(.cpu1);
    try std.testing.expect(try session.machine(.cpu1) == &m1);
    try std.testing.expect(try session.itmPort(.cpu1) == &m1.itm);
    try std.testing.expect(try session.breakpointExists(.cpu1, point));
    try std.testing.expectEqual(watch_table.Kind.write, (try session.watchKind(.cpu1, watch)).?);
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try session.flushItm(.cpu1, &out.writer, true);
    try std.testing.expectEqual(api.Core.cpu0, session.currentCore());
    try std.testing.expectEqual(@as(u64, 17), session.live.budget);
    try std.testing.expectEqual(@as(u64, 0), cpu0.slots);
    try std.testing.expectEqual(@as(u64, 0), cpu1.slots);
}

const ClockBoard = struct {
    base: *test_timebase.TimeBase,

    fn tick(context: *anyopaque, guest: test_Guest, instructions: u32) anyerror!void {
        _ = guest;
        const self: *ClockBoard = @ptrCast(@alignCast(context));
        self.base.advance(instructions);
    }
};

const InputBoard = struct {
    events: *test_input_script.Script,
    panel: *test_gt911.Panel,
    pins: *gpio.Gpio,
    input: *touch_input.Input,
    now_ns: u64 = 0,

    fn tick(context: *anyopaque, guest: test_Guest, instructions: u32) anyerror!void {
        _ = guest;
        const self: *InputBoard = @ptrCast(@alignCast(context));
        self.now_ns += @as(u64, instructions) * 50_000_000;
        self.events.dispatch(self.now_ns, self.panel, self.pins, self.input);
    }
};

test "session now exposes board virtual nanoseconds across a run" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    const live: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    var session: api.Session = .{ .live = live };
    var base: test_timebase.TimeBase = .{};
    var board = ClockBoard{ .base = &base };
    var store = try test_Store.init(null);
    defer store.deinit();
    session.attachTimeBase(&base);
    session.attachBoard(.cpu0, .{ .context = &board, .tickFn = ClockBoard.tick }, .{ .store = &store });

    try std.testing.expectEqual(@as(u64, 0), try session.now());
    _ = try session.step(.cpu0);
    try std.testing.expectEqual(@as(u64, 1), try session.now());
}

test "core fault event keeps the core, stop address, order and virtual time" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    const live: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 1 };
    var session: api.Session = .{ .live = live };
    var base: test_timebase.TimeBase = .{};
    session.attachTimeBase(&base);
    try session.setRegister(.cpu0, .pc, memory.bytes.len);
    const subscription = try session.subscribe();

    const ended = try session.step(.cpu0);
    try std.testing.expectEqual(.core, std.meta.activeTag(ended));
    try std.testing.expectEqual(@as(u32, memory.bytes.len), ended.core.bus_fault);
    var events: [2]api.Event = undefined;
    const got = session.pollEvents(subscription, &events).?;
    try std.testing.expectEqual(@as(usize, 2), got.count);
    try std.testing.expectEqual(api.Event.Kind.stopped, events[0].kind);
    try std.testing.expectEqual(api.Event.Kind.fault, events[1].kind);
    try std.testing.expectEqual(api.Core.cpu0, events[1].core);
    try std.testing.expectEqual(@as(u64, 0), events[1].virtual_ns);
    try std.testing.expectEqual(@as(?u32, memory.bytes.len), events[1].payload.fault.address);
}

test "one API loads and drives CPU0 and CPU1 with per-core registers, memory, and breakpoints" {
    var memory0 = Ram.init();
    var memory1 = Ram.init();
    var cpu0: Cpu = .{ .bus = memory0.view() };
    var cpu1: Cpu = .{ .bus = memory1.view() };
    try cpu0.reset(0);
    try cpu1.reset(0);
    var machine0 = test_Machine{};
    var machine1 = test_Machine{};
    var live: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu0 }, .machine = &machine0, .budget = 100 };
    live.other = .{ .core = .{ .cpu = &cpu1 }, .machine = &machine1, .budget = 100, .index = 1 };

    var session: api.Session = .{ .live = live };
    var loader: LoadLog = .{};
    session.attachLoader(.{ .context = &loader, .loadFn = LoadLog.load });
    const slow_subscriber = try session.subscribe();
    const observer = try session.subscribe();
    try std.testing.expect(session.hasCore(.cpu0));
    try std.testing.expect(session.hasCore(.cpu1));

    try session.load(.cpu0, "cpu0-image");
    try session.load(.cpu1, "cpu1-image");
    try std.testing.expectEqual(@as(usize, 1), loader.calls[0]);
    try std.testing.expectEqual(@as(usize, 1), loader.calls[1]);

    const id = try session.setBreakpoint(.cpu1, .{ .address = 0x0E });
    const ended1 = try session.run(.cpu1, .run);
    try std.testing.expectEqual(.breakpoint, std.meta.activeTag(ended1.stop));
    try std.testing.expectEqual(@as(u32, 0x0E), try session.register(.cpu1, .pc));
    try std.testing.expectEqual(@as(u32, 0x08), try session.register(.cpu0, .pc));

    try session.setRegister(.cpu0, .r0, 0x1234);
    try std.testing.expectEqual(@as(u32, 0x1234), try session.register(.cpu0, .r0));
    try session.write(.cpu1, 0x20, &.{ 0x34, 0x12 });
    var bytes: [2]u8 = undefined;
    try session.read(.cpu1, 0x20, &bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12 }, &bytes);

    try session.clearBreakpoint(.cpu1, id);
    try session.setSpeed(.cpu1, 2);
    try std.testing.expectEqual(@as(u64, 2_000_000), session.live.budget);
    const ended0 = try session.step(.cpu0);
    try std.testing.expectEqual(.stepped, std.meta.activeTag(ended0.stop));
    try std.testing.expectEqual(@as(u32, 0x0A), try session.register(.cpu0, .pc));
    _ = try session.register(.cpu1, .pc);
    try std.testing.expectEqual(api.Core.cpu0, session.currentCore());
    try std.testing.expectEqual(@as(u64, 100), session.live.budget);
    var queued_events: [32]api.Event = undefined;
    const observed = session.pollEvents(observer, &queued_events).?;
    try std.testing.expect(observed.count >= 8);
    const delivered = session.pollEvents(slow_subscriber, &queued_events).?;
    try std.testing.expect(delivered.count >= 8);
    try std.testing.expectEqual(@as(u64, 0), queued_events[0].virtual_ns);
    try session.pause(.cpu0);
    const paused = session.pollEvents(observer, &queued_events).?;
    try std.testing.expectEqual(@as(usize, 1), paused.count);
    try std.testing.expectEqual(api.Event.Kind.paused, queued_events[0].kind);
    try std.testing.expectEqual(api.Core.cpu0, queued_events[0].core);
}

test "session input calls advance the board and expose firmware touch reports" {
    var memory = Ram.init();
    for (memory.bytes[8..], 0..) |*byte, index| {
        byte.* = if (index % 2 == 0) 0x00 else 0xBF;
    }
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    const live: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 1 };
    var session: api.Session = .{ .live = live };
    var events = test_input_script.Script{};
    var panel = test_gt911.Panel{};
    var pins = switches.pulled();
    var input = touch_input.Input{ .switches = &switches.user };
    var board = InputBoard{ .events = &events, .panel = &panel, .pins = &pins, .input = &input };
    var store = try test_Store.init(null);
    defer store.deinit();
    session.attachInputScript(&events);
    session.attachBoard(.cpu0, .{ .context = &board, .tickFn = InputBoard.tick }, .{ .store = &store });

    try session.swipe(.cpu0, 100_000_000, .{ .x = 900, .y = 700 }, .{ .x = 100, .y = 700 }, 100_000_000);
    try session.tap(.cpu0, 50_000_000, 300, 400);
    try session.longpress(.cpu0, 250_000_000, .{ .x = 500, .y = 500 }, 100_000_000);
    try session.button(.cpu0, 400_000_000, .sw1);

    _ = try session.step(.cpu0);
    try std.testing.expectEqual(test_gt911.Contact{ .x = 300, .y = 400 }, firmwareReport(&panel).?);
    try std.testing.expectError(error.InputInPast, session.tap(.cpu0, 25_000_000, 0, 0));

    _ = try session.step(.cpu0);
    try std.testing.expectEqual(test_gt911.Contact{ .x = 900, .y = 700 }, firmwareReport(&panel).?);
    _ = try session.step(.cpu0);
    try std.testing.expectEqual(test_gt911.Contact{ .x = 500, .y = 700 }, firmwareReport(&panel).?);
    _ = try session.step(.cpu0);
    try std.testing.expectEqual(test_gt911.Contact{ .x = 100, .y = 700 }, firmwareReport(&panel).?);

    _ = try session.step(.cpu0);
    _ = try session.step(.cpu0);
    try std.testing.expectEqual(test_gt911.Contact{ .x = 500, .y = 500 }, firmwareReport(&panel).?);
    _ = try session.step(.cpu0);
    _ = try session.step(.cpu0);
    try std.testing.expect(!pins.pinLevel(switches.user[0].port, switches.user[0].pin));
    _ = try session.step(.cpu0);
    _ = try session.step(.cpu0);
    try std.testing.expect(pins.pinLevel(switches.user[0].port, switches.user[0].pin));
}

test "session lists widgets and taps the named widget center" {
    var memory = Ram.init();
    for (memory.bytes[8..], 0..) |*byte, index| {
        byte.* = if (index % 2 == 0) 0x00 else 0xBF;
    }
    const tree_address: u32 = 256;
    var channel: [16 + 88]u8 = @splat(0);
    std.mem.writeInt(u32, channel[0..4], 0x52385754, .little);
    std.mem.writeInt(u16, channel[4..6], 1, .little);
    std.mem.writeInt(u16, channel[6..8], 1, .little);
    std.mem.writeInt(u32, channel[8..12], 7, .little);
    const record = channel[16..];
    putText(record[0..32], "settings_button");
    putText(record[32..48], "button");
    putText(record[48..72], "ready");
    std.mem.writeInt(i32, record[72..76], 200, .little);
    std.mem.writeInt(i32, record[76..80], 300, .little);
    std.mem.writeInt(i32, record[80..84], 100, .little);
    std.mem.writeInt(i32, record[84..88], 50, .little);
    @memcpy(memory.bytes[tree_address..][0..channel.len], &channel);

    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    const live: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 1 };
    var session: api.Session = .{ .live = live };
    var loader: LoadLog = .{};
    session.attachLoader(.{ .context = &loader, .loadFn = LoadLog.load });
    var image: [256]u8 = @splat(0);
    widgetTreeElf(&image, tree_address);
    try session.load(.cpu0, &image);
    var events = test_input_script.Script{};
    var panel = test_gt911.Panel{};
    var pins = gpio.Gpio.init();
    var input = touch_input.Input{};
    var board = InputBoard{ .events = &events, .panel = &panel, .pins = &pins, .input = &input };
    var store = try test_Store.init(null);
    defer store.deinit();
    session.attachInputScript(&events);
    session.attachBoard(.cpu0, .{ .context = &board, .tickFn = InputBoard.tick }, .{ .store = &store });

    const widgets = try session.widgets(std.testing.allocator, .cpu0);
    defer std.testing.allocator.free(widgets);
    try std.testing.expectEqual(@as(usize, 1), widgets.len);
    try std.testing.expectEqualStrings("settings_button", widgets[0].nameSlice());
    try std.testing.expectEqualStrings("button", widgets[0].kindSlice());
    try std.testing.expectEqualStrings("ready", widgets[0].stateSlice());
    try std.testing.expectEqual(test_widget_tree.Rect{ .x = 200, .y = 300, .w = 100, .h = 50 }, widgets[0].rect);

    try session.tapWidget(std.testing.allocator, .cpu0, 50_000_000, "settings_button");
    _ = try session.step(.cpu0);
    try std.testing.expectEqual(test_gt911.Contact{ .x = 250, .y = 325 }, firmwareReport(&panel).?);
    try std.testing.expectError(
        error.WidgetNotFound,
        session.tapWidget(std.testing.allocator, .cpu0, 100_000_000, "missing"),
    );
    try std.testing.expectError(
        error.BadPart,
        session.tapWidgetPart(std.testing.allocator, .cpu0, 100_000_000, "settings_button", .{ .cell = 0 }),
    );

    try session.tapWidgetPart(
        std.testing.allocator,
        .cpu0,
        150_000_000,
        "settings_button",
        .{ .at = .{ .x_pct = 10, .y_pct = 80 } },
    );
    var report: ?test_gt911.Contact = null;
    for (0..4) |_| {
        _ = try session.step(.cpu0);
        report = firmwareReport(&panel) orelse continue;
        if (report.?.x != 250) break;
    }
    try std.testing.expectEqual(test_gt911.Contact{ .x = 210, .y = 340 }, report.?);
}

fn widgetTreeElf(out: []u8, address: u32) void {
    @memcpy(out[0..4], "\x7fELF");
    out[4] = 1;
    out[5] = 1;
    std.mem.writeInt(u16, out[18..20], 40, .little);
    std.mem.writeInt(u32, out[32..36], 52, .little);
    std.mem.writeInt(u16, out[46..48], 40, .little);
    std.mem.writeInt(u16, out[48..50], 3, .little);
    std.mem.writeInt(u16, out[50..52], 0, .little);
    const symtab = out[92..132];
    std.mem.writeInt(u32, symtab[4..8], 2, .little);
    std.mem.writeInt(u32, symtab[16..20], 172, .little);
    std.mem.writeInt(u32, symtab[20..24], 32, .little);
    std.mem.writeInt(u32, symtab[24..28], 2, .little);
    std.mem.writeInt(u32, symtab[32..36], 4, .little);
    std.mem.writeInt(u32, symtab[36..40], 16, .little);
    const strings = out[132..172];
    std.mem.writeInt(u32, strings[4..8], 3, .little);
    std.mem.writeInt(u32, strings[16..20], 204, .little);
    const symbol_name = "\x00fw_widget_debug_tree\x00";
    std.mem.writeInt(u32, strings[20..24], @intCast(symbol_name.len), .little);
    std.mem.writeInt(u32, out[188..192], 1, .little);
    std.mem.writeInt(u32, out[192..196], address, .little);
    @memcpy(out[204..][0..symbol_name.len], symbol_name);
}

fn putText(out: []u8, value: []const u8) void {
    @memcpy(out[0..value.len], value);
}

fn firmwareReport(panel: *test_gt911.Panel) ?test_gt911.Contact {
    var status: [1]u8 = undefined;
    panel.pointer = test_gt911.reg.status;
    _ = panel.read(&status);
    if (status[0] & test_gt911.status.ready == 0) return null;
    var record: [test_gt911.record.bytes]u8 = undefined;
    panel.pointer = test_gt911.reg.point0;
    _ = panel.read(&record);
    panel.pointer = test_gt911.reg.status;
    panel.taken = test_gt911.pointer_bytes;
    panel.write(0);
    return .{ .x = @as(u16, record[2]) << 8 | record[1], .y = @as(u16, record[4]) << 8 | record[3] };
}

const SpeedLog = struct {
    milli: [4]?u64 = undefined,
    count: usize = 0,

    fn set(context: *anyopaque, milli: ?u64) anyerror!void {
        const self: *SpeedLog = @ptrCast(@alignCast(context));
        self.milli[self.count] = milli;
        self.count += 1;
    }
};

test "a speed change reaches the attached hook in thousandths; a refused one reaches nothing" {
    var memory = Ram.init();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var session: api.Session = .{ .live = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 } };
    try session.setSpeed(.cpu0, 2);
    var log: SpeedLog = .{};
    session.speed = .{ .context = &log, .setFn = SpeedLog.set };
    try session.setSpeed(.cpu0, 0.25);
    try session.setSpeed(.cpu0, 5);
    try std.testing.expectError(error.InvalidSpeed, session.setSpeed(.cpu0, 0));
    try std.testing.expectError(error.InvalidSpeed, session.setSpeed(.cpu0, 2_000_000));
    try std.testing.expectEqualSlices(?u64, &.{ 250, 5000 }, log.milli[0..log.count]);
    try std.testing.expectEqual(@as(u64, 5_000_000), session.live.budget);
    try session.setSpeed(.cpu0, null);
    try std.testing.expectEqualSlices(?u64, &.{ 250, 5000, null }, log.milli[0..log.count]);
}

test {
    _ = board_faults;
    _ = stream;
    _ = watch_table;
    _ = zig_drive;
    _ = zig_session;
}

const test_self = @This();

const bus = chip.core.cpu.bus;
const Cpu = chip.core.cpu.cpu.Cpu;
const test_Store = chip.core.cpu.memory.store.Store;
const test_Guest = chip.core.cpu.memory.guest.Guest;
const api = test_self;
const test_Machine = stop_machine.Machine;
const test_input_script = test_ra8_components.input_script;
const test_gt911 = test_ra8_components.gt911;
const gpio = chip.periph.gpio;
const touch_input = test_ra8_components.touch_input;
const switches = ra8_board.switches;
const test_timebase = chip.periph.clocks.timebase;

/// A small RAM image with an initial vector table and three Thumb instructions.
const Ram = struct {
    bytes: [8192]u8 = @splat(0),

    fn init() Ram {
        var memory: Ram = .{};
        const code = [_]u8{ 0x40, 0, 0, 0, 0x09, 0, 0, 0, 0x00, 0xBF, 0xAF, 0xF3, 0x00, 0x80, 0x00, 0xBF, 0x80, 0xBA };
        @memcpy(memory.bytes[0..code.len], &code);
        return memory;
    }

    fn view(self: *Ram) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + bytes.len > self.bytes.len) return error.Unmapped;
        @memcpy(self.bytes[address..][0..bytes.len], bytes);
    }
};

const LoadLog = struct {
    calls: [2]usize = .{ 0, 0 },

    fn load(context: *anyopaque, core: api.Core, image: []const u8) anyerror!void {
        const self: *LoadLog = @ptrCast(@alignCast(context));
        if (image.len == 0) return error.EmptyImage;
        self.calls[@backingInt(core)] += 1;
    }
};
