//! Scheduler boundaries, snapshot edges, and warm reboot during a core run.
const std = @import("std");

const boot = @import("boot.zig");
const cpu_mod = @import("cpu.zig");

const Boundary = boot.Boundary;
const Snapshot = boot.Snapshot;
const Owed = boot.Owed;
const Reboot = @import("../reboot.zig").Reboot;
const scheduler = @import("../scheduler/scheduler.zig");
const Until = @import("../until.zig").Until;

/// The budget in stretches, each closed by the boundary. A stretch the core
/// stops inside is not closed: it never ran to its edge. `owed` carries a
/// stretch across a save and a load (RA8EMU-700).
pub fn stretches(
    cpu: *cpu_mod.Cpu,
    budget: u64,
    boundary: ?Boundary,
    until: ?*Until,
    owed: *Owed,
    snapshot: ?Snapshot,
) !cpu_mod.Stop {
    _ = until;
    const edge = boundary orelse return cpu.run(budget);
    if (cpu.cut) |latch| latch.instruction = &cpu.slots;
    var local: scheduler.State = .{};
    const saved = edge.saved orelse &local;
    if (saved.stretch.full == 0) saved.stretch.carry = owed.in;
    owed.out = 0;
    var left = budget;
    while (left > 0) {
        // A loaded run can begin after CPU0 already finished this interval.
        if (saved.cut or saved.at.phase != .cpu0) {
            if (try finishLoadedPhase(cpu, edge, saved, snapshot)) return .count;
            continue;
        }
        const done = try stepCpu0Interval(cpu, edge, saved, snapshot, &left, owed);
        if (done) |stopped| return stopped;
    }
    return .count;
}

fn stepCpu0Interval(
    cpu: *cpu_mod.Cpu,
    edge: Boundary,
    saved: *scheduler.State,
    snapshot: ?Snapshot,
    left: *u64,
    owed: *Owed,
) !?cpu_mod.Stop {
    if (saved.stretch.full == 0) saved.open(@max(widthOf(cpu, edge), saved.stretch.carry), cpu.slots);
    const progress = advance(cpu, saved, left.*);
    left.* -|= progress.elapsed;
    if (progress.stopped != .count or (!progress.cut and saved.stretch.carry < saved.stretch.full)) {
        owed.out = saved.stretch.carry;
        return progress.stopped;
    }
    saved.endCpu0(progress.cut, false);
    if (try closeBoundary(cpu, edge, saved, snapshot)) return .count;
    return null;
}

fn finishLoadedPhase(cpu: *cpu_mod.Cpu, edge: Boundary, saved: *scheduler.State, snapshot: ?Snapshot) !bool {
    if (saved.at.phase == .cpu0) saved.endCpu0(true, false);
    if (saved.at.phase == .cpu1) saved.endCpu0(false, false);
    return closeBoundary(cpu, edge, saved, snapshot);
}

/// A `--snapshot-at` write, once its time has come (RA8EMU-769).
fn midway(hook: Snapshot, cpu: *const cpu_mod.Cpu) !void {
    const due = hook.dueFn orelse return;
    const write = hook.atFn orelse return;
    if (due(hook.context)) try write(hook.context, cpu);
}

/// The next stretch's width: the boundary's, reached to the next edge by
/// its `sleepFn` while the core sleeps with nothing to wake it.
fn widthOf(cpu: *cpu_mod.Cpu, edge: Boundary) u32 {
    _ = cpu;
    const normal = @max(1, edge.widthFn(edge.context));
    const reach = edge.sleepFn orelse return normal;
    return @max(normal, reach(edge.context, normal));
}

/// A warm reboot of the Zig core: SP and PC from the vector table, PRIMASK clear, handler frames
/// abandoned, RAM kept. The retired count is the run's, so it carries on.
fn rebooted(cpu: *cpu_mod.Cpu, pending: *Reboot) !void {
    pending.requested = false;
    pending.performed +%= 1;
    const retired = cpu.retired;
    try cpu.reset(pending.vector_base);
    cpu.retired = retired;
}

/// Charge the board, advance the scheduler, then process stop/reboot/snapshot hooks.
fn closeBoundary(cpu: *cpu_mod.Cpu, edge: Boundary, saved: *scheduler.State, snapshot: ?Snapshot) !bool {
    if (edge.waitFn) |wait| wait(edge.context, cpu.waiting != null);
    try edge.closeFn(edge.context, saved.stretch.carry);
    saved.next();
    if (edge.doneFn) |done| if (done(edge.context)) return true;
    if (edge.reboot) |pending| if (pending.requested) try rebooted(cpu, pending);
    if (snapshot) |hook| try midway(hook, cpu);
    return false;
}

const Progress = struct { elapsed: u64, stopped: cpu_mod.Stop, cut: bool };

fn advance(cpu: *cpu_mod.Cpu, saved: *scheduler.State, left: u64) Progress {
    const width: u32 = @intCast(@min(left, saved.stretch.left()));
    const before = cpu.slots;
    const stopped = cpu.runToCount(width, cpu.slots +| width);
    const ran: u32 = @intCast(@min(cpu.slots -| before, std.math.maxInt(u32)));
    // A sleeping core can consume the interval without executing every slot.
    const elapsed = if (stopped == .count and cpu.waiting != null) width else ran;
    saved.advance(elapsed, ran);
    const cut_pending = if (cpu.cut) |latch| latch.takePending() else null;
    const cut = cut_pending != null;
    saved.cut = cut;
    saved.cut_pending = cut_pending orelse .{};
    return .{ .elapsed = elapsed, .stopped = stopped, .cut = cut };
}

test "stretches without boundary delegates directly to cpu.run" {
    var ram = nopLoopRam();
    var cpu = try test_ram.boot(&ram);
    var owed: Owed = .{};
    const stopped = try stretches(&cpu, 5, null, null, &owed, null);
    try std.testing.expectEqual(cpu_mod.Stop.count, stopped);
    try std.testing.expectEqual(@as(u64, 5), cpu.retired);
}

test "stretches closes boundary edges, advances scheduler rounds, and applies sleepFn reach" {
    var ram = nopLoopRam();
    var cpu = try test_ram.boot(&ram);
    var probe: BoundaryProbe = .{ .width = 3, .sleep_reach = 5 };
    var saved: scheduler.State = .{};
    var owed: Owed = .{};

    const stopped = try stretches(&cpu, 10, probe.boundary(&saved), null, &owed, null);
    try std.testing.expectEqual(cpu_mod.Stop.count, stopped);
    try std.testing.expectEqual(@as(u32, 2), probe.closes);
    try std.testing.expectEqual(@as(u64, 10), probe.total_charged);
    try std.testing.expectEqual(@as(u64, 2), saved.at.r);
    try std.testing.expectEqual(@as(u32, 0), owed.out);
}

test "stretches preserves owed carry on partial stop and handles owed exceeding width without underflow" {
    var ram = nopLoopRam();
    var cpu = try test_ram.boot(&ram);
    var probe: BoundaryProbe = .{ .width = 8 };
    var saved: scheduler.State = .{};
    var owed: Owed = .{ .in = 2 };

    // Budget 3 runs 3 instructions -> carry 5 < full 8, boundary stays open with owed.out = 5.
    const s1 = try stretches(&cpu, 3, probe.boundary(&saved), null, &owed, null);
    try std.testing.expectEqual(cpu_mod.Stop.count, s1);
    try std.testing.expectEqual(@as(u32, 0), probe.closes);
    try std.testing.expectEqual(@as(u32, 5), owed.out);

    // Carried owed.in (12) > width (4) must clamp full >= carry instead of underflowing stretch.left().
    var fresh: scheduler.State = .{};
    var big_owed: Owed = .{ .in = 12 };
    var probe2: BoundaryProbe = .{ .width = 4 };
    const s2 = try stretches(&cpu, 1, probe2.boundary(&fresh), null, &big_owed, null);
    try std.testing.expectEqual(cpu_mod.Stop.count, s2);
    try std.testing.expectEqual(@as(u32, 1), probe2.closes);
    try std.testing.expectEqual(@as(u64, 12), probe2.total_charged);
}

test "stretches finishes loaded cut and cpu1 phases before starting next cpu0 stretch" {
    var ram = nopLoopRam();
    var cpu = try test_ram.boot(&ram);
    var probe: BoundaryProbe = .{ .width = 2 };
    var saved: scheduler.State = .{};
    saved.open(4, 0);
    saved.advance(4, 4);
    saved.endCpu0(false, true);
    try std.testing.expectEqual(scheduler.position.Phase.cpu1, saved.at.phase);

    var owed: Owed = .{};
    const stopped = try stretches(&cpu, 2, probe.boundary(&saved), null, &owed, null);
    try std.testing.expectEqual(cpu_mod.Stop.count, stopped);
    // First close completes the loaded cpu1 phase (4), second close completes the new cpu0 stretch (2).
    try std.testing.expectEqual(@as(u32, 2), probe.closes);
    try std.testing.expectEqual(@as(u64, 6), probe.total_charged);
    try std.testing.expectEqual(@as(u64, 2), saved.at.r);
}

test "stretches handles doneFn stop, warm reboot preserving retired count, and midway snapshot hook" {
    var ram = nopLoopRam();
    var cpu = try test_ram.boot(&ram);
    var reboot: Reboot = .{ .vector_base = test_ram.base, .requested = true };
    var probe: BoundaryProbe = .{ .width = 2, .stop_after = 2, .reboot = &reboot };
    var snap: SnapshotProbe = .{};
    var saved: scheduler.State = .{};
    var owed: Owed = .{};

    const stopped = try stretches(&cpu, 20, probe.boundary(&saved), null, &owed, snap.snapshot());
    try std.testing.expectEqual(cpu_mod.Stop.count, stopped);
    try std.testing.expectEqual(@as(u32, 2), probe.closes);
    try std.testing.expectEqual(@as(u32, 1), reboot.performed);
    try std.testing.expect(!reboot.requested);
    try std.testing.expectEqual(@as(u64, 4), cpu.retired);
    try std.testing.expectEqual(@as(u32, 1), snap.writes);
}

const test_ram = @import("exception/test_ram.zig");

fn nopLoopRam() test_ram.Ram {
    var ram: test_ram.Ram = .{};
    // Thumb NOP (0xBF00) followed by B -4 (0xE7FD) looping back to code.
    ram.putHalf(test_ram.code, 0xBF00);
    ram.putHalf(test_ram.code + 2, 0xE7FD);
    return ram;
}

const BoundaryProbe = struct {
    width: u32 = 4,
    sleep_reach: ?u32 = null,
    stop_after: ?u32 = null,
    reboot: ?*Reboot = null,
    closes: u32 = 0,
    total_charged: u64 = 0,

    fn boundary(self: *BoundaryProbe, saved: *scheduler.State) Boundary {
        return .{
            .context = self,
            .widthFn = widthFn,
            .closeFn = closeFn,
            .doneFn = if (self.stop_after != null) doneFn else null,
            .sleepFn = if (self.sleep_reach != null) sleepFn else null,
            .reboot = self.reboot,
            .saved = saved,
        };
    }

    fn widthFn(ctx: *anyopaque) u32 {
        const self: *BoundaryProbe = @ptrCast(@alignCast(ctx));
        return self.width;
    }

    fn closeFn(ctx: *anyopaque, instructions: u32) anyerror!void {
        const self: *BoundaryProbe = @ptrCast(@alignCast(ctx));
        self.closes += 1;
        self.total_charged += instructions;
    }

    fn doneFn(ctx: *anyopaque) bool {
        const self: *BoundaryProbe = @ptrCast(@alignCast(ctx));
        return self.closes >= (self.stop_after orelse return false);
    }

    fn sleepFn(ctx: *anyopaque, _: u32) u32 {
        const self: *BoundaryProbe = @ptrCast(@alignCast(ctx));
        return self.sleep_reach orelse 0;
    }
};

const SnapshotProbe = struct {
    writes: u32 = 0,

    fn snapshot(self: *SnapshotProbe) Snapshot {
        return .{ .context = self, .dueFn = dueFn, .atFn = atFn };
    }

    fn dueFn(ctx: *anyopaque) bool {
        const self: *SnapshotProbe = @ptrCast(@alignCast(ctx));
        return self.writes == 0;
    }

    fn atFn(ctx: *anyopaque, _: *const cpu_mod.Cpu) anyerror!void {
        const self: *SnapshotProbe = @ptrCast(@alignCast(ctx));
        self.writes += 1;
    }
};
