//! The machine the reverse window drives in a real session (section 2.5):
//! the window port over the harness's live session and its save files.
//!
//! A replayed slot is a one-instruction run with the session muted, so
//! nothing it passes is recorded again. The live run's own slot is the
//! session's run, unmuted, so checkpoints, landings and interventions
//! record as they do for any live run; the window driver (window.zig)
//! feeds it the command and reads back how the slot ended.
const board_api = @import("ra8_board");

const std = @import("std");

const api = @import("../api.zig");
const core_stream = @import("../board/core_stream.zig");
const external_backing = @import("ra8_board").external.backing;
const line = @import("../line.zig");
const micro_checkpoint = @import("../history/micro_checkpoint.zig");
const port_mod = @import("../history/window_port.zig");
const round = @import("../zig/round.zig");
const state = @import("../board/state.zig");

const BoardBus = @import("ra8_chip").core.cpu.board_bus.BoardBus;

const ppb_base: u32 = 0xE000_0000;
const ppb_span: u32 = 0x10_0000;
const Position = port_mod.Position;
const Core = port_mod.Core;

pub const Machine = struct {
    session: *api.Session,
    files: *state.Files,
    /// The bus whose touched hook counts into `touched`.
    bus: *BoardBus,
    /// A replayed slot is in flight: the window's own walk, not the run.
    muted: bool = false,
    slot_mode: bool = false,
    slot_budget: u64 = std.math.maxInt(u64),
    slot_target: ?round.Target = null,
    last_cpu0_elapsed: u64 = 0,
    /// The live run's command, for the first slot of a run; later slots
    /// carry on with the stop machine as it stands.
    command: api.Run = .cont,
    first: bool = true,
    /// The images' identity as the last side save saw it; the images change
    /// only with a load, which saves the side again.
    identity: ?board_api.snapshot.run.Identity = null,
    /// Peripheral and system-control accesses so far (the bus's touched hook).
    touched: u64 = 0,
    /// Block-to-section mapping and per-slot board touch tracker for micro-checkpoints.
    section_table: micro_checkpoint.BlockSectionTable = .{},
    micro_tracker: ?micro_checkpoint.TouchedTracker = null,
    /// How the last live slot ended, and whether it ran at all.
    ended: api.Ended = .count,
    ran: bool = false,

    pub fn initMicroTracker(self: *Machine) void {
        self.section_table = .{};
        self.section_table.buildFromBus(&self.files.board.bus);
        self.micro_tracker = micro_checkpoint.TouchedTracker.init(&self.section_table);
    }

    pub fn port(self: *Machine) port_mod.Port {
        return .{ .context = self, .vtable = &vtable };
    }

    /// The position the run stands at, on the line it runs on. A machine
    /// that has not run yet stands at its boundary's own saved round.
    pub fn position(self: *const Machine) Position {
        const session = self.session;
        var at = line.currentPosition(session);
        if (session.grid != null) return at;
        const edge = session.live.boundary orelse return at;
        const branch = at.branch;
        at = (edge.saved orelse &session.live.saved).at;
        at.branch = branch;
        return at;
    }

    /// Starts a live run: its first slot arms `command`.
    pub fn begin(self: *Machine, command: api.Run) void {
        self.command = command;
        self.first = true;
    }

    /// Runs the live run on from where it stands, unrecorded: the first
    /// call arms the command, later ones carry on.
    pub fn raw(self: *Machine) !api.Ended {
        const live = &self.session.live;
        const ended = if (self.first) try live.go(self.command) else try live.goOn();
        self.first = false;
        self.ran = true;
        self.ended = ended;
        return ended;
    }

    /// Runs one scheduler slot of the live run, arming `command` on the first
    /// slot and carrying on across subsequent slots of the same command.
    fn rawSlot(self: *Machine) !api.Ended {
        const live = &self.session.live;
        if (self.first) {
            if (live.boundary) |edge| if (live.index == 1 and edge.pair == null) return error.CoreNotAttached;
            switch (self.command) {
                .run => {
                    if (live.started) return error.AlreadyRunning;
                    live.machine.begin();
                },
                .cont => if (live.started) live.machine.proceed() else live.machine.begin(),
                .step => live.machine.step(),
                .next => live.machine.stepOver(),
                .finish => live.machine.stepOut(live.core.register(.lr), live.core.register(.sp)),
            }
            self.first = false;
        }
        const res = try live.stepSlot(self.slot_budget, self.slot_target);
        self.last_cpu0_elapsed = res.cpu0_elapsed;
        self.ran = true;
        self.ended = res.ended;
        return res.ended;
    }

    /// The core a slot taken now runs on: the one whose phase it is.
    pub fn coreAt(self: *const Machine) Core {
        return if (self.position().phase == .cpu1) .cpu1 else .cpu0;
    }

    pub fn cpuOf(self: *const Machine, core: Core) ?*port_mod.Cpu {
        return switch (core) {
            .cpu0 => self.files.cpu,
            .cpu1 => if (self.files.pair) |pair| &pair.core.cpu else null,
        };
    }

    const vtable: port_mod.Port.VTable = .{
        .position = vPosition,
        .line = vLine,
        .cpu = vCpu,
        .step = vStep,
        .saveFull = saveFull,
        .restoreFull = restoreFull,
        .saveSide = saveSide,
        .loadSide = loadSide,
        .liveStep = liveStep,
        .saveCore = saveCore,
        .touches = touches,
        .beginMicro = vBeginMicro,
        .touchedMask = vTouchedMask,
    };

    fn of(context: *anyopaque) *Machine {
        return @ptrCast(@alignCast(context));
    }

    fn vPosition(context: *anyopaque) Position {
        return of(context).position();
    }

    fn vLine(context: *anyopaque) u32 {
        return of(context).position().branch;
    }

    fn vCpu(context: *anyopaque, core: Core) ?*port_mod.Cpu {
        return of(context).cpuOf(core);
    }

    /// One replayed slot: a one-instruction run, muted, on the core's turn.
    fn vStep(context: *anyopaque, core: Core) anyerror!void {
        const self = of(context);
        const session = self.session;
        const asked: api.Core = if (core == .cpu0) .cpu0 else .cpu1;
        const selected = session.currentCore();
        const prior = budgetOf(session, asked);
        const was_replaying = session.replaying;
        const was_muted = self.muted;
        session.setReplaying(true);
        self.muted = true;
        self.slot_mode = true;
        defer {
            self.slot_mode = false;
            self.muted = was_muted;
            session.setReplaying(was_replaying);
            session.setRunBudget(asked, prior) catch |err| {
                std.log.warn("window_machine: restore run budget failed: {s}", .{@errorName(err)});
            };
            session.select(selected) catch |err| {
                std.log.warn("window_machine: restore selected core failed: {s}", .{@errorName(err)});
            };
        }
        try session.setRunBudget(asked, 1);
        const ended = try session.run(asked, .cont);
        if (ended != .count) return error.UnexpectedStop;
    }

    /// One live slot: the session's own run, one instruction, or the one
    /// canonical stop a step asks for.
    fn liveStep(context: *anyopaque, core: Core) anyerror!void {
        _ = core;
        const self = of(context);
        const before = self.position();
        const ended = try self.rawSlot();
        if (ended != .count and std.meta.eql(before, self.position())) return port_mod.StepError.NoSlot;
    }

    fn saveFull(context: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        try of(context).files.writeTo(writer);
    }

    /// The window's own restore: the whole save stream, without telling the
    /// session to forget its window.
    fn restoreFull(context: *anyopaque, bytes: []const u8) anyerror!void {
        try of(context).files.readParts(bytes, .{});
    }

    fn saveCore(context: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        const self = of(context);
        const identity = self.identity orelse return error.NoIdentity;
        try core_stream.write(self.files, identity, writer);
    }

    fn touches(context: *anyopaque) u64 {
        const self = of(context);
        var sum = self.touched;
        if (external_backing.fabricOf(self.files.store)) |fabric| {
            for (fabric.regions) |r| {
                sum +%= r.reads +% r.writes;
            }
            for (fabric.pending) |p| {
                sum +%= p;
            }
        }
        return sum;
    }

    /// The bus's touched hook: counts the access. A read of the system
    /// control space is not one: the poll for exceptions and the debugger's
    /// cycle projection make them on every run, and what such a read can
    /// change (SysTick's flag) lives in the core sections.
    pub fn touch(context: *anyopaque, address: u32, is_write: bool) void {
        if (!is_write and address -% ppb_base < ppb_span) return;
        const self = of(context);
        self.touched +%= 1;
        if (self.micro_tracker) |*tracker| {
            if (tracker.armed) tracker.touch(self.section_table.lookup(address));
        }
    }

    fn vBeginMicro(context: *anyopaque) void {
        if (of(context).micro_tracker) |*tracker| tracker.arm();
    }

    fn vTouchedMask(context: *anyopaque) u64 {
        if (of(context).micro_tracker) |*tracker| {
            const mask = tracker.touched_mask;
            tracker.disarm();
            return mask;
        }
        return 0;
    }

    fn saveSide(context: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        const self = of(context);
        self.identity = self.files.identity();
        try self.files.writeParts(writer, .{ .memory = false });
    }

    fn loadSide(context: *anyopaque, bytes: []const u8, board: bool) anyerror!void {
        try of(context).files.readParts(bytes, .{ .memory = false, .board = board });
    }
};

/// The run budget `core` holds now, whether it has the session or is parked.
fn budgetOf(session: *const api.Session, core: api.Core) u64 {
    const live = &session.live;
    if (live.index == @backingInt(core)) return live.budget;
    return if (live.other) |parked| parked.budget else live.budget;
}
