//! A Zig run's boundary close on the shared 1 ns wall clock (RA8EMU-643):
//! CPU0's stretch, charged at the image rate when the run is rate scaled
//! (RA8EMU-526), CPU1's round and any external-memory stalls the fabric owes
//! each initiator. The longest of them is what the board, both SysTick banks
//! and the window pacer see.
const std = @import("std");

const backing = @import("ra8_board").external.backing;
const board_boundary = @import("../board/boundary.zig");
const Clock = @import("../run/clock.zig").Clock;
const clocks = @import("ra8_chip").periph.clocks;

/// Charge `instructions` retired by CPU0 to both cores and the board.
pub fn close(clock: *Clock, instructions: u32) !void {
    const rate_scaled = clock.rateScaled();
    const cycles: u64 = if (rate_scaled) scaled: {
        const value = @as(u64, instructions) * clock.boundary_hz.? + clock.cycle_remainder;
        clock.cycle_remainder = value % clocks.timebase.default_hz;
        break :scaled value / clocks.timebase.default_hz;
    } else instructions;
    const fabric = backing.fabricOf(clock.memory.store);
    const cpu0_stall = if (fabric) |unit| unit.takePending(.cpu0) else 0;
    const cpu1_ran = runSecondCore(clock, instructions, rate_scaled);
    const cpu1_stall = if (fabric) |unit| unit.takePending(.cpu1) else 0;
    const ethos_stall = if (fabric) |unit| unit.takePending(.ethos_u55) else 0;
    const duration = @max(@max(cycles +| cpu0_stall, cpu1_ran +| cpu1_stall), ethos_stall);
    if (clock.cpu1) |second| second.advanceTime(duration -| cpu1_ran);
    clock.wall_cycles +|= duration;
    if (fabric) |unit| unit.setWall(clock.wall_cycles);
    try chargeBoardDuration(clock, duration);
    if (clock.board.reboot) |pending| if (pending.requested) clock.board.events.clearLatches();
    clock.accounted += instructions;
    clock.resume_boundary = false;
    clock.resume_unscaled = false;
    if (clock.board.display.output.vsync) |*vsync| try vsync.settle(clock.board.time.base.now());
    clock.boundary_hz = null;
}

fn runSecondCore(clock: *Clock, instructions: u32, rate_scaled: bool) u64 {
    const second = clock.cpu1 orelse return 0;
    if (clock.saved.cut) return 0;
    const before = second.core.cpu.slots;
    if (rate_scaled) {
        second.roundAt(instructions, clock.boundary_hz.?);
    } else {
        second.round(instructions);
    }
    clock.saved.lengths[1] += @intCast(second.core.cpu.slots - before);
    return second.last_ran;
}

fn chargeBoardDuration(clock: *Clock, duration: u64) !void {
    var left = duration;
    var pending_cut = clock.saved.cut_pending;
    while (left != 0) {
        const piece: u32 = @intCast(@min(left, std.math.maxInt(u32)));
        try board_boundary.charge(
            clock.timebase,
            &clock.ns_timebase,
            clock.memory,
            piece,
            clock.saved.cut,
            &pending_cut,
        );
        try clock.board.tick(clock.memory, piece);
        left -= piece;
    }
}

/// Close what the boot retired past the last boundary, then once more for
/// fabric service owed with nothing retired: vector reads, a faulting
/// fetch, or a synchronous NPU command.
pub fn finish(clock: *Clock, ran: u64) !void {
    _ = ran;
    if (clock.saved.stretch.carry != 0) {
        try close(clock, clock.saved.stretch.carry);
        clock.saved.next();
    }
    try close(clock, 0);
}
