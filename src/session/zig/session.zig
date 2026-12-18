//! The run commands on the Zig core (RA8EMU-105). This is run, cont,
//! step, next and finish, arming the shared stop machine but
//! running the core through src/session/zig/drive.zig. Its view() hands the
//! printers and the unwinder the Zig core, so `registers`, `x`, `print`
//! and `bt` read the core.
//!
//! With a board boundary both cores follow one saved round. Selection
//! changes the view, while all-stop preserves the current round phase.
//! A bare core without a boundary retains its standalone driver.
const std = @import("std");

const chip = @import("ra8_chip");
const core_view = @import("../core_view.zig");
const history_checkpoint = @import("../history/checkpoint.zig");
const round = @import("round.zig");
const scheduler = @import("ra8_chip").core.scheduler;
const stop_machine = @import("../stop_machine.zig");
const test_view = @import("../view.zig");
const watch_bus = @import("../watch/bus.zig");
const zig_boundary = @import("boundary.zig");
const zig_core = @import("core.zig");
const zig_cycles = @import("cycles.zig");
const zig_drive = @import("drive.zig");

pub const Error = error{ AlreadyRunning, CoreNotAttached, BoundaryFailed, SecondCore };

/// The commands that run the core.
pub const Command = enum { run, cont, step, next, finish };

/// One core's half of the session, held while the other core has it.
pub const Slot = struct {
    core: zig_core.ZigCore,
    machine: *stop_machine.Machine,
    started: bool = false,
    watch: ?*watch_bus.WatchBus = null,
    clock: zig_cycles.Clock = .{},
    index: u8 = 1,
    budget: u64 = 1_000_000,
};

pub const ZigSession = struct {
    core: zig_core.ZigCore,
    machine: *stop_machine.Machine,
    /// Instructions one command may run before it gives up.
    budget: u64,
    started: bool = false,
    /// The core's bus with the debugger listening, so watches and DWT data
    /// matches see its accesses. Null runs without them.
    watch: ?*watch_bus.WatchBus = null,
    /// DWT_CYCCNT and DFSR as the debugger reads them.
    clock: zig_cycles.Clock = .{},
    /// Which CPU the fields above describe.
    index: u8 = 0,
    /// The other CPU, parked while this one has the session. Null on a
    /// single-core session.
    other: ?Slot = null,
    /// The board's boundary, passed whichever core runs (RA8EMU-709). Null
    /// runs the core alone, as a bare-core session does.
    boundary: ?zig_boundary.Boundary = null,
    saved: scheduler.State = .{},
    ended_index: u8 = 0,
    /// The closed-round checkpoint policy, when armed (RA8EMU-1196).
    checkpoints: ?*history_checkpoint.Checkpoint = null,

    /// Give the session to CPU `index`. The core left behind holds where
    /// it stopped, with its own breaks, watches and clock.
    pub fn switchTo(self: *ZigSession, index: u8) Error!void {
        if (index == self.index) return;
        const parked = self.other orelse return Error.CoreNotAttached;
        self.other = .{
            .core = self.core,
            .machine = self.machine,
            .started = self.started,
            .watch = self.watch,
            .clock = self.clock,
            .index = self.index,
            .budget = self.budget,
        };
        self.core = parked.core;
        self.machine = parked.machine;
        self.started = parked.started;
        self.watch = parked.watch;
        self.clock = parked.clock;
        self.index = parked.index;
        self.budget = parked.budget;
    }

    /// Arm the machine for `command`, then run.
    pub fn go(self: *ZigSession, command: Command) Error!zig_drive.Ended {
        if (self.boundary) |edge| if (self.index == 1 and edge.pair == null) return Error.CoreNotAttached;
        switch (command) {
            .run => {
                if (self.started) return Error.AlreadyRunning;
                self.machine.begin();
            },
            .cont => if (self.started) self.machine.proceed() else self.machine.begin(),
            .step => self.machine.step(),
            .next => self.machine.stepOver(),
            .finish => self.machine.stepOut(self.core.register(.lr), self.core.register(.sp)),
        }
        return self.launch(command == .step);
    }

    /// Carries on a run `go(.cont)` left at its budget, with the stop
    /// machine as it stands: no resume grace, so a break on the next
    /// instruction still stops. A run that stopped does not carry on.
    pub fn goOn(self: *ZigSession) Error!zig_drive.Ended {
        if (self.boundary) |edge| if (self.index == 1 and edge.pair == null) return Error.CoreNotAttached;
        return self.launch(false);
    }

    fn launch(self: *ZigSession, stepping: bool) Error!zig_drive.Ended {
        self.started = true;
        self.ended_index = self.index;
        const edge = self.boundary orelse return zig_drive.runClocked(
            self.core,
            self.machine,
            self.budget,
            self.watch,
            &self.clock,
        );
        const target: ?round.Target = if (stepping) .{
            .core = @intCast(self.index),
            .slots = self.core.cpu.slots + 1,
        } else null;
        if (self.other) |*other| {
            if (!other.started) other.machine.begin() else if (other.machine.mode == .halted) other.machine.proceed();
            other.started = true;
        }
        defer zig_boundary.observe(edge);
        return round.run(self, edge, target);
    }

    /// Runs one scheduler slot on the phase's active core.
    pub fn stepSlot(self: *ZigSession, cpu0_budget: u64, target: ?round.Target) Error!round.SlotStep {
        self.started = true;
        self.ended_index = self.index;
        const edge = self.boundary orelse {
            const want = @min(@as(u64, 1), cpu0_budget);
            const before = self.core.cpu.slots;
            const ended = zig_drive.runClocked(self.core, self.machine, want, self.watch, &self.clock);
            return .{ .ended = ended, .cpu0_elapsed = self.core.cpu.slots - before };
        };
        if (self.other) |*other| {
            if (!other.started) other.machine.begin() else if (other.machine.mode == .halted) other.machine.proceed();
            other.started = true;
        }
        defer zig_boundary.observe(edge);
        return round.runSlot(self, edge, cpu0_budget, target);
    }

    pub fn launchStepFallback(self: *ZigSession, target: round.Target) Error!zig_drive.Ended {
        self.started = true;
        self.ended_index = self.index;
        const edge = self.boundary orelse return zig_drive.runClocked(
            self.core,
            self.machine,
            self.budget,
            self.watch,
            &self.clock,
        );
        if (self.other) |*other| {
            if (!other.started) other.machine.begin() else if (other.machine.mode == .halted) other.machine.proceed();
            other.started = true;
        }
        defer zig_boundary.observe(edge);
        return round.run(self, edge, target);
    }

    /// Arms the closed-round checkpoints on the session's boundary.
    /// Refuses while a second core is attached (RA8EMU-768), the rule
    /// the wire snapshot and restore methods follow.
    pub fn armCheckpoints(self: *ZigSession, checkpoints: *history_checkpoint.Checkpoint) Error!void {
        if (self.other != null) return Error.SecondCore;
        self.checkpoints = checkpoints;
        if (self.boundary) |*edge| {
            edge.checkpoint_context = checkpoints;
            edge.checkpointFn = &history_checkpoint.Checkpoint.hook;
        }
    }

    /// The machine store behind this session's boundary, if any.
    pub fn store(self: ZigSession) ?*chip.core.cpu.memory.store.Store {
        if (self.boundary) |b| return b.store;
        return null;
    }

    /// The core as the printers and the unwinder read it.
    pub fn view(self: ZigSession) core_view.View {
        return .{ .zig = self.core };
    }

    /// Replay toward C_S(target), using the caller's bounded CPU0-time budget.
    /// A phase-end count is reached in the next eligible turn of that core.
    pub fn runToCount(self: *ZigSession, core: u1, target: u64) Error!zig_drive.Ended {
        const edge = self.boundary orelse return Error.BoundaryFailed;
        if (core == 1 and (self.other == null or edge.pair == null)) return Error.CoreNotAttached;
        self.machine.begin();
        self.started = true;
        if (self.other) |*other| {
            other.machine.begin();
            other.started = true;
        }
        defer zig_boundary.observe(edge);
        return round.run(self, edge, .{ .core = core, .slots = target });
    }
};

const test_self = @This();

const test_bus = chip.core.cpu.bus;
const Cpu = chip.core.cpu.cpu.Cpu;
const test_Machine = stop_machine.Machine;
const session_view = test_view;
const zig_session = test_self;

const NoTick = struct {
    fn tick(_: *anyopaque, _: u32) anyerror!void {
        return error.UnexpectedTick;
    }
};

test "grid strict an unattached canonical core is refused before any turn or tick" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine: test_Machine = .{};
    var session: zig_session.ZigSession = .{
        .core = .{ .cpu = &cpu },
        .machine = &machine,
        .budget = 100,
        .boundary = .{ .context = &cpu, .tickFn = NoTick.tick },
    };
    try std.testing.expectError(zig_session.Error.CoreNotAttached, session.runToCount(1, 1));
    try std.testing.expectEqual(@as(u64, 0), cpu.slots);
    try std.testing.expect(!session.started);
}

/// 64 bytes of RAM at address 0, the vector table first.
const Ram = struct {
    bytes: [64]u8,

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + from.len > self.bytes.len) return test_bus.Error.Unmapped;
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

test "run stops on a break and a second run is refused" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    const id = try machine.addBreak(.{ .address = 0x0E });
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    try std.testing.expectEqual(id, (try session.go(.run)).stop.breakpoint);
    try std.testing.expectEqual(@as(u32, 0x0E), cpu.regs.pc);
    try std.testing.expectError(zig_session.Error.AlreadyRunning, session.go(.run));
}

test "step runs one instruction and cont runs on to the core's own stop" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    try std.testing.expect((try session.go(.step)).stop == .stepped);
    try std.testing.expectEqual(@as(u32, 0x0A), cpu.regs.pc);
    try std.testing.expect((try session.go(.cont)) == .core);
    try std.testing.expectEqual(@as(u32, 0x10), cpu.regs.pc);
}

test "finish runs until the return address in lr" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    cpu.regs.lr = 0x0F;
    var machine = test_Machine{};
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    try std.testing.expect((try session.go(.finish)).stop == .stepped);
    try std.testing.expectEqual(@as(u32, 0x0E), cpu.regs.pc);
}

test "the register dump reads the Zig core" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    const session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 1 };
    var text: [1024]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&text);
    try session_view.registers(&stream, session.view());
    try std.testing.expect(std.mem.indexOf(u8, stream.buffered(), "pc  0x00000008") != null);
    try std.testing.expect(std.mem.indexOf(u8, stream.buffered(), "sp  0x00000040") != null);
}

test "switchTo with no second core is refused" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 1 };
    try session.switchTo(0);
    try std.testing.expectError(zig_session.Error.CoreNotAttached, session.switchTo(1));
}

test "only the selected core runs, and each keeps its own breaks" {
    var memory0 = ram();
    var memory1 = ram();
    var cpu0: Cpu = .{ .bus = memory0.view() };
    var cpu1: Cpu = .{ .bus = memory1.view() };
    try cpu0.reset(0);
    try cpu1.reset(0);
    var machine0 = test_Machine{};
    var machine1 = test_Machine{};
    _ = try machine1.addBreak(.{ .address = 0x0E });
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu0 }, .machine = &machine0, .budget = 100 };
    session.other = .{ .core = .{ .cpu = &cpu1 }, .machine = &machine1 };
    try std.testing.expect((try session.go(.step)).stop == .stepped);
    try std.testing.expectEqual(@as(u32, 0x0A), cpu0.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x08), cpu1.regs.pc);
    try session.switchTo(1);
    try std.testing.expectEqual(@as(u8, 1), session.index);
    try std.testing.expect((try session.go(.run)).stop == .breakpoint);
    try std.testing.expectEqual(@as(u32, 0x0E), cpu1.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x0A), cpu0.regs.pc);
    try session.switchTo(0);
    try std.testing.expect((try session.go(.cont)) == .core);
    try std.testing.expectEqual(@as(u32, 0x10), cpu0.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x0E), cpu1.regs.pc);
}

/// A board that must not tick, counting the observations a run's return makes.
const Probe = struct {
    ticked: u32 = 0,
    observed: u32 = 0,

    fn tick(context: *anyopaque, _: u32) anyerror!void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.ticked += 1;
    }

    fn observe(context: *anyopaque) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.observed += 1;
    }
};

test "a budget return inside an open interval is observed once, without a tick or a guest step" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var probe: Probe = .{};
    var saved: chip.core.scheduler.State = .{};
    const edge: zig_boundary.Boundary = .{
        .context = &probe,
        .tickFn = Probe.tick,
        .chunk = 1000,
        .saved = &saved,
        .observeFn = Probe.observe,
    };
    var session: zig_session.ZigSession = .{
        .core = .{ .cpu = &cpu },
        .machine = &machine,
        .budget = 2,
        .boundary = edge,
    };
    _ = try session.go(.cont);
    try std.testing.expectEqual(@as(u32, 1), probe.observed);
    try std.testing.expectEqual(@as(u32, 0), probe.ticked);
    try std.testing.expect(saved.stretch.left() > 0);
    const slots = cpu.slots;
    const pc = cpu.regs.pc;
    const carry = saved.stretch.carry;
    zig_boundary.observe(edge);
    try std.testing.expectEqual(@as(u32, 2), probe.observed);
    try std.testing.expectEqual(slots, cpu.slots);
    try std.testing.expectEqual(pc, cpu.regs.pc);
    try std.testing.expectEqual(carry, saved.stretch.carry);
    try std.testing.expectEqual(@as(u32, 0), probe.ticked);
}

test "a runToCount return inside an open interval is observed once, without a tick or a guest step" {
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var probe: Probe = .{};
    var saved: chip.core.scheduler.State = .{};
    const edge: zig_boundary.Boundary = .{
        .context = &probe,
        .tickFn = Probe.tick,
        .chunk = 1000,
        .saved = &saved,
        .observeFn = Probe.observe,
    };
    var session: zig_session.ZigSession = .{
        .core = .{ .cpu = &cpu },
        .machine = &machine,
        .budget = 5,
        .boundary = edge,
    };
    const ended = try session.runToCount(0, 2);
    try std.testing.expectEqual(@as(u32, 1), probe.observed);
    try std.testing.expectEqual(@as(u32, 0), probe.ticked);
    try std.testing.expect(ended.stop == .stepped);
    try std.testing.expect(saved.stretch.left() > 0);
}

test "a boundary failure return is observed on the way out" {
    const Boom = struct {
        attempted: u32 = 0,
        observed: u32 = 0,

        fn tick(context: *anyopaque, _: u32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.attempted += 1;
            return error.BoomTick;
        }

        fn observe(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.observed += 1;
        }
    };
    var memory = ram();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var boom: Boom = .{};
    var saved: chip.core.scheduler.State = .{};
    const edge: zig_boundary.Boundary = .{
        .context = &boom,
        .tickFn = Boom.tick,
        .chunk = 1,
        .saved = &saved,
        .observeFn = Boom.observe,
    };
    var session: zig_session.ZigSession = .{
        .core = .{ .cpu = &cpu },
        .machine = &machine,
        .budget = 5,
        .boundary = edge,
    };
    try std.testing.expectError(zig_session.Error.BoundaryFailed, session.go(.cont));
    try std.testing.expectEqual(@as(u32, 1), boom.observed);
    try std.testing.expectEqual(@as(u32, 1), boom.attempted);
}
