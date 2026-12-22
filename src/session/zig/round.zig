//! CPU0, then the latched CPU1 turn, then one atomic board completion.
const std = @import("std");

const chip = @import("ra8_chip");

const scheduler = chip.core.scheduler;
const boundary = @import("boundary.zig");
const CutBus = @import("cut_bus.zig").CutBus;
const drive = @import("drive.zig");
const session = @import("session.zig");

pub const Target = struct { core: u1, slots: u64 };
pub const SlotStep = struct { ended: drive.Ended, cpu0_elapsed: u64 = 0 };

pub fn run(live: *session.ZigSession, edge: boundary.Boundary, target: ?Target) session.Error!drive.Ended {
    const selected = live.index;
    const budget = live.budget;
    errdefer {
        live.switchTo(selected) catch |err| {
            std.log.debug("switchTo({d}) failed: {s}", .{ selected, @errorName(err) });
        };
    }
    const saved = edge.saved orelse &live.saved;
    try live.switchTo(0);
    const cpu0 = live.core.cpu;
    var cutting: CutBus = undefined;
    const inner = cpu0.bus;
    const prev_cut = cpu0.cut;
    if (edge.cut) |cut| {
        cut.requester = &cpu0.banked;
        cut.instruction = &cpu0.slots;
        cutting = .{ .inner = inner, .cut = cut };
        cpu0.bus = cutting.view();
        cpu0.cut = cut;
    }
    defer {
        cpu0.bus = inner;
        cpu0.cut = prev_cut;
    }
    if (live.other) |other| scheduler.pairEvents(cpu0, other.core.cpu);
    var running: Round = .{ .live = live, .saved = saved, .edge = edge, .left = budget, .target = target };
    const ended = while (true) if (try running.advance()) |hit| break hit;
    cpu0.bus = inner;
    cpu0.cut = prev_cut;
    try live.switchTo(selected);
    return ended;
}

pub fn runSlot(
    live: *session.ZigSession,
    edge: boundary.Boundary,
    cpu0_budget: u64,
    target: ?Target,
) session.Error!SlotStep {
    const selected = live.index;
    errdefer {
        live.switchTo(selected) catch |err| {
            std.log.debug("switchTo({d}) failed: {s}", .{ selected, @errorName(err) });
        };
    }
    const saved = edge.saved orelse &live.saved;
    try live.switchTo(0);
    const cpu0 = live.core.cpu;
    var cutting: CutBus = undefined;
    const inner = cpu0.bus;
    const prev_cut = cpu0.cut;
    if (edge.cut) |cut| {
        cut.requester = &cpu0.banked;
        cut.instruction = &cpu0.slots;
        cutting = .{ .inner = inner, .cut = cut };
        cpu0.bus = cutting.view();
        cpu0.cut = cut;
    }
    defer {
        cpu0.bus = inner;
        cpu0.cut = prev_cut;
    }
    if (live.other) |other| scheduler.pairEvents(cpu0, other.core.cpu);
    if (saved.at.phase == .board) try closeBoard(saved, edge);
    const step = switch (saved.at.phase) {
        .cpu0 => try slotCpu0(live, saved, edge, cpu0_budget, target),
        .cpu1 => try slotCpu1(live, saved, edge, target),
        .board => unreachable,
    };
    cpu0.bus = inner;
    cpu0.cut = prev_cut;
    try live.switchTo(selected);
    return step;
}

fn limitOf(target: ?Target, core: u1) ?u64 {
    const asked = target orelse return null;
    return if (asked.core == core) asked.slots else null;
}

fn closeBoard(saved: *scheduler.State, edge: boundary.Boundary) session.Error!void {
    try edge.tick(saved.stretch.carry);
    saved.next();
    try edge.checkpoint(saved.at.r);
}

fn finishCpu0Phase(saved: *scheduler.State, edge: boundary.Boundary) session.Error!void {
    if (saved.at.phase == .board) return closeBoard(saved, edge);
    const pair = edge.pair orelse return closeBoard(saved, edge);
    const carry = saved.stretch.carry;
    const inactive = carry == 0 or pair.second.state.fault != null or
        pair.second.state.heldInReset(pair.core.memory) or
        pair.second.state.turn(carry) == 0;
    if (!inactive) return;
    pair.openTurn(carry, chip.periph.clocks.timebase.default_hz);
    if (pair.second.state.fault != null or pair.turn_state.open) pair.closeTurn();
    try closeBoard(saved, edge);
}

fn checkStepTarget(
    live: *session.ZigSession,
    saved: *scheduler.State,
    edge: boundary.Boundary,
    target: ?Target,
    cpu0_elapsed: u64,
) session.Error!SlotStep {
    const asked = target orelse return .{ .ended = .count, .cpu0_elapsed = cpu0_elapsed };
    const phase_core: u1 = if (saved.at.phase == .cpu1) 1 else 0;
    if (asked.core != phase_core) return .{ .ended = .count, .cpu0_elapsed = cpu0_elapsed };
    try live.switchTo(asked.core);
    const cpu = live.core.cpu;
    if (cpu.slots < asked.slots or cpu.waiting != null) return .{ .ended = .count, .cpu0_elapsed = cpu0_elapsed };
    if (asked.core == 0) {
        if (saved.stretch.full == 0) {
            saved.open(boundary.widthOf(edge), cpu.slots);
            saved.base[1] = if (live.other) |other| other.core.cpu.slots else 0;
        }
        return .{ .ended = stepped(live, saved), .cpu0_elapsed = cpu0_elapsed };
    }
    const pair = edge.pair orelse return error.CoreNotAttached;
    pair.openTurn(saved.stretch.carry, chip.periph.clocks.timebase.default_hz);
    if (pair.second.state.fault != null) pair.closeTurn();
    if (!pair.turn_state.open) {
        try closeBoard(saved, edge);
        return .{ .ended = .count, .cpu0_elapsed = cpu0_elapsed };
    }
    const settled = stepped(live, saved);
    if (settled == .core) pair.second.state.fault = .{ .pc = cpu.regs.pc, .detail = @tagName(settled.core) };
    return .{ .ended = settled, .cpu0_elapsed = cpu0_elapsed };
}

fn slotCpu0(
    live: *session.ZigSession,
    saved: *scheduler.State,
    edge: boundary.Boundary,
    cpu0_budget: u64,
    target: ?Target,
) session.Error!SlotStep {
    try live.switchTo(0);
    if (saved.cut) {
        saved.endCpu0(true, edge.pair != null);
        try finishCpu0Phase(saved, edge);
        return checkStepTarget(live, saved, edge, target, 0);
    }
    const cpu = live.core.cpu;
    if (cpu0Exhausted(cpu, cpu0_budget, target)) return .{ .ended = .count };
    ensureCpu0Stretch(live, saved, edge);
    const max_stretch = cpu0StretchWant(saved, cpu0_budget, target);
    const want = @min(@as(u64, 1), max_stretch);
    const slice = runCpu0Slice(live, saved, edge, want, max_stretch, limitOf(target, 0));
    if (slice.stopped_ended) |done| return .{ .ended = done, .cpu0_elapsed = slice.elapsed };
    if (slice.cut or saved.stretch.left() == 0) {
        saved.endCpu0(slice.cut, edge.pair != null);
        try finishCpu0Phase(saved, edge);
    }
    return checkStepTarget(live, saved, edge, target, slice.elapsed);
}

const Cpu0SliceResult = struct {
    elapsed: u64,
    cut: bool,
    stopped_ended: ?drive.Ended = null,
};

fn cpu0Exhausted(cpu: anytype, budget: u64, target: ?Target) bool {
    if (budget != 0) return false;
    const lim = limitOf(target, 0);
    if (target == null and (lim == null or cpu.slots < lim.?)) return true;
    return lim != null and cpu.waiting != null;
}

fn ensureCpu0Stretch(live: *session.ZigSession, saved: *scheduler.State, edge: boundary.Boundary) void {
    if (saved.stretch.full != 0) return;
    saved.open(boundary.widthOf(edge), live.core.cpu.slots);
    saved.base[1] = if (live.other) |other| other.core.cpu.slots else 0;
}

fn cpu0StretchWant(saved: *const scheduler.State, budget: u64, target: ?Target) u64 {
    if (target != null and budget == 0) return saved.stretch.left();
    return @min(budget, saved.stretch.left());
}

fn runCpu0Slice(
    live: *session.ZigSession,
    saved: *scheduler.State,
    edge: boundary.Boundary,
    want: u64,
    idle_span: u64,
    lim: ?u64,
) Cpu0SliceResult {
    const cpu = live.core.cpu;
    var slots: u64 = 0;
    const ended = drive.runTarget(live.core, live.machine, want, live.watch, &live.clock, &slots, lim);
    const elapsed = if (ended == .count and cpu.waiting != null) idle_span else slots;
    cpu.idle_cycles +|= elapsed -| slots;
    saved.advance(@intCast(elapsed), @intCast(slots));
    const pending = if (edge.cut) |latch| latch.takePending() else null;
    const cut = pending != null;
    saved.cut = cut;
    saved.cut_pending = pending orelse .{};
    if (ended != .count) return .{ .elapsed = elapsed, .cut = cut, .stopped_ended = stopped(live, saved, ended) };
    // A store can both cut the interval and trigger a data comparator.
    if (cut and live.machine.halting and live.machine.pendingData()) {
        var none: u64 = 0;
        const polled = drive.runTarget(live.core, live.machine, 0, live.watch, &live.clock, &none, cpu.slots);
        if (polled != .count) {
            return .{ .elapsed = elapsed, .cut = cut, .stopped_ended = stopped(live, saved, polled) };
        }
    }
    return .{ .elapsed = elapsed, .cut = cut };
}

fn slotCpu1(
    live: *session.ZigSession,
    saved: *scheduler.State,
    edge: boundary.Boundary,
    target: ?Target,
) session.Error!SlotStep {
    const pair = edge.pair orelse return error.CoreNotAttached;
    try live.switchTo(1);
    pair.openTurn(saved.stretch.carry, chip.periph.clocks.timebase.default_hz);
    if (pair.second.state.fault != null) pair.closeTurn();
    if (!pair.turn_state.open) {
        try closeBoard(saved, edge);
        return checkStepTarget(live, saved, edge, target, 0);
    }
    const cpu = live.core.cpu;
    const rem: u64 = pair.turn_state.share - pair.turn_state.elapsed;
    const want = @min(@as(u64, 1), rem);
    var slots: u64 = 0;
    const ended = drive.runTarget(live.core, live.machine, want, live.watch, &live.clock, &slots, limitOf(target, 1));
    const elapsed = if (ended == .count and cpu.waiting != null) rem else slots;
    cpu.idle_cycles +|= elapsed -| slots;
    pair.noteTurn(@intCast(elapsed), @intCast(slots));
    saved.lengths[1] += @intCast(slots);
    saved.at.o = saved.lengths[1];
    saved.at.gap = .retired;
    if (ended == .core) pair.second.state.fault = .{ .pc = cpu.regs.pc, .detail = @tagName(ended.core) };
    if (ended != .count) return .{ .ended = stopped(live, saved, ended) };
    if (pair.turn_state.elapsed == pair.turn_state.share) {
        pair.closeTurn();
        try closeBoard(saved, edge);
    }
    const out = try checkStepTarget(live, saved, edge, target, 0);
    if (out.ended == .core) pair.second.state.fault = .{ .pc = cpu.regs.pc, .detail = @tagName(out.ended.core) };
    return out;
}

const Round = struct {
    live: *session.ZigSession,
    saved: *scheduler.State,
    edge: boundary.Boundary,
    left: u64,
    target: ?Target,

    fn advance(self: *Round) session.Error!?drive.Ended {
        return switch (self.saved.at.phase) {
            .cpu0 => self.cpu0(),
            .cpu1 => self.cpu1(),
            .board => done: {
                try self.edge.tick(self.saved.stretch.carry);
                self.saved.next();
                try self.edge.checkpoint(self.saved.at.r);
                break :done null;
            },
        };
    }

    fn limit(self: *const Round, core: u1) ?u64 {
        const asked = self.target orelse return null;
        return if (asked.core == core) asked.slots else null;
    }

    fn cpu0(self: *Round) session.Error!?drive.Ended {
        const saved = self.saved;
        const live = self.live;
        try live.switchTo(0);
        if (saved.cut) {
            saved.endCpu0(true, self.edge.pair != null);
            return null;
        }
        const cpu = live.core.cpu;
        if (cpu0Exhausted(cpu, self.left, self.target)) return .count;
        ensureCpu0Stretch(live, saved, self.edge);
        const want = cpu0StretchWant(saved, self.left, self.target);
        const slice = runCpu0Slice(live, saved, self.edge, want, want, self.limit(0));
        self.left -|= slice.elapsed;
        if (slice.stopped_ended) |done| return done;
        if (slice.cut or saved.stretch.left() == 0) {
            saved.endCpu0(slice.cut, self.edge.pair != null);
            return null;
        }
        if (self.limit(0)) |at| {
            if (cpu.slots >= at and cpu.waiting == null) return stepped(live, saved);
        }
        return if (slice.elapsed == 0) drive.Ended.count else null;
    }

    fn cpu1(self: *Round) session.Error!?drive.Ended {
        const saved = self.saved;
        const live = self.live;
        const pair = self.edge.pair orelse return error.CoreNotAttached;
        try live.switchTo(1);
        pair.openTurn(saved.stretch.carry, chip.periph.clocks.timebase.default_hz);
        if (pair.second.state.fault != null) pair.closeTurn();
        if (!pair.turn_state.open) {
            self.boardPhase();
            return if (self.target != null and self.left == 0) drive.Ended.count else null;
        }
        const cpu = live.core.cpu;
        const want = pair.turn_state.share - pair.turn_state.elapsed;
        var slots: u64 = 0;
        const ended = drive.runTarget(live.core, live.machine, want, live.watch, &live.clock, &slots, self.limit(1));
        const elapsed = if (ended == .count and cpu.waiting != null) want else slots;
        cpu.idle_cycles +|= elapsed -| slots;
        pair.noteTurn(@intCast(elapsed), @intCast(slots));
        saved.lengths[1] += @intCast(slots);
        saved.at.o = saved.lengths[1];
        if (ended == .core) pair.second.state.fault = .{ .pc = cpu.regs.pc, .detail = @tagName(ended.core) };
        if (ended != .count) return stopped(live, saved, ended);
        return self.settleCpu1(pair, cpu, elapsed);
    }

    fn settleCpu1(self: *Round, pair: anytype, cpu: anytype, elapsed: u64) ?drive.Ended {
        if (pair.turn_state.elapsed == pair.turn_state.share) {
            pair.closeTurn();
            self.boardPhase();
            return null;
        }
        if (self.limit(1)) |at| {
            if (cpu.slots >= at and cpu.waiting == null) {
                const settled = stepped(self.live, self.saved);
                if (settled == .core) {
                    pair.second.state.fault = .{ .pc = cpu.regs.pc, .detail = @tagName(settled.core) };
                }
                return settled;
            }
            if (self.left == 0 and cpu.waiting != null) return .count;
        }
        return if (elapsed == 0) drive.Ended.count else null;
    }

    fn boardPhase(self: *Round) void {
        self.saved.at.phase = .board;
        self.saved.at.o = 0;
        self.saved.at.gap = .retired;
    }
};

fn stopped(live: *session.ZigSession, saved: *scheduler.State, ended: drive.Ended) drive.Ended {
    saved.at.gap = boundary.gapOf(ended);
    live.ended_index = live.index;
    return ended;
}

/// The target slot is canonical after its poll. A host budget that ended on
/// the slot has not polled yet, so poll here without running an instruction.
fn stepped(live: *session.ZigSession, saved: *scheduler.State) drive.Ended {
    var none: u64 = 0;
    const polled = drive.runTarget(live.core, live.machine, 0, live.watch, &live.clock, &none, live.core.cpu.slots);
    if (polled != .count) return stopped(live, saved, polled);
    live.machine.mode = .halted;
    live.ended_index = live.index;
    saved.at.gap = .polled;
    return .{ .stop = .stepped };
}
