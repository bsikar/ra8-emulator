//! CPU1's run state, apart from whatever runs its instructions (RA8EMU-589).
//! A Zig CPU1 on its own store (RA8EMU-588) carries one. Everything here
//! reads and writes CPU1's memory only through a memory.Guest.
const std = @import("std");

const clocks = @import("../../periph/clocks.zig");
const fault = @import("../fault.zig");
const Guest = @import("../cpu/memory/guest/guest.zig").Guest;
const memmap = @import("../memmap.zig");
const nvic = @import("../../periph/nvic/nvic.zig");
const rate = @import("../rate.zig");
const second_wait = @import("wait.zig");
const Wiring = @import("wiring.zig").Wiring;

const chip_root = @import("../../root.zig");

pub const State = struct {
    /// Where CPU1 stopped at the end of its last turn.
    pc: u32 = 0,
    /// Instructions CPU1 has run so far.
    ran: usize = 0,
    /// Turns CPU1 has been given, including ones it spent parked.
    turns: usize = 0,
    /// Set once CPU1 stops on a fault; it stays halted from then on.
    fault: ?fault.Fault = null,
    /// CPU1's own NVIC, vectored from its own table.
    interrupts: nvic.Nvic = .{},
    /// CPU1's Secure SysTick, which also keeps its DWT_CYCCNT.
    timebase: clocks.Clocks = .{},
    /// CPU1 parked in WFE, and what woke it.
    wait: second_wait.Wait = .{},
    /// The board's wiring, for a system reset that holds CPU1 until CPU0
    /// releases it.
    wiring: ?Wiring = null,
    resets_seen: u32 = 0,
    /// CPU1 is held in reset (initial reset or after a system reset) until released.
    held: bool = false,
    /// CPU1 is live-stalled by `CPU1WAITCR.CPUWAIT == 1` after release.
    /// Distinct from `held`: clearing `CPUWAIT` resumes live execution without
    /// calling `leaveReset()` or resetting from `INITVTOR`.
    wait_stalled: bool = false,
    restarts: u32 = 0,
    /// Set when CPU1 leaves reset and its registers still need the reset
    /// vector; whoever runs CPU1's instructions clears it.
    unvectored: bool = false,
    vector_base: u32 = 0,
    /// Bytes of CPU1's image loaded at open.
    written: u32 = 0,
    /// SCKDIVCR2, which sizes CPU1's turns against CPU0's.
    dividers: ?*const u16 = null,

    /// CPU1's turn, in instructions, for one CPU0 round of `round`.
    pub fn turn(self: *const State, round: u32) u32 {
        if (self.wiring) |w| if (w.clock_ratio) |ratio| return rate.ratioTurn(round, ratio);
        const word = if (self.dividers) |at| at.* else 0;
        return rate.turn(round, word);
    }

    /// Whether CPU1 sits in reset after a system reset (or initial hold). Once
    /// CPU0 releases it (`ACTCSR.ACT == 1` and `CPUWAIT == 0`), its VTOR is
    /// primed through `memory` and it is marked unvectored.
    ///
    /// Live `CPU1WAITCR.CPUWAIT` stall state is tracked separately in
    /// `wait_stalled` so pausing and resuming CPU1 never resets it.
    pub fn heldInReset(self: *State, memory: Guest) bool {
        const wiring = self.wiring orelse return self.held;
        if (wiring.reboot.*) |pending| {
            if (pending.performed != self.resets_seen) {
                self.resets_seen = pending.performed;
                self.held = true;
            }
        }
        if (wiring.hold_while_gated and !wiring.releaseRunning()) self.held = true;
        if (self.held and wiring.releaseRunning()) self.leaveReset(memory, wiring.releaseInitVtor());
        self.wait_stalled = !self.held and wiring.releaseWaitStalled();
        return self.held;
    }

    /// True when CPU1 cannot execute instructions this turn: either held in
    /// reset (`held`) or live-paused by `CPU1WAITCR.CPUWAIT` (`wait_stalled`).
    pub fn paused(self: *State, memory: Guest) bool {
        return self.heldInReset(memory) or self.wait_stalled;
    }

    fn leaveReset(self: *State, memory: Guest, initvtor: u32) void {
        const base = if (initvtor != 0) initvtor else self.vector_base;
        self.held = false;
        self.wait_stalled = false;
        self.restarts +%= 1;
        self.unvectored = true;
        self.vector_base = base;
        self.interrupts = .{ .vector_base = base };
        self.wait = .{};
        memory.writeWord(memmap.scb.vtor, base) catch |err| {
            self.fault = .{ .pc = base, .detail = @errorName(err) };
        };
    }
};

const test_State = chip_root.core.second.core.State;

test "a state with no dividers gives CPU1 the whole round" {
    const state: test_State = .{};
    try std.testing.expectEqual(chip_root.core.second.core.rate.turn(1000, 0), state.turn(1000));
}

test "a state with no board is never held in reset" {
    var state: test_State = .{};
    var store = try chip_root.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    try std.testing.expect(!state.heldInReset(.{ .store = &store }));
    try std.testing.expectEqual(@as(u32, 0), state.restarts);
}

test "leaveReset records a fault when seeding VTOR fails" {
    var state: test_State = .{};
    const empty_map: chip_root.core.machine.memory.MemoryMap = .{ .regions = &.{} };
    var store = try chip_root.core.cpu.memory.store.Store.initFor(null, &empty_map);
    defer store.deinit();
    state.leaveReset(.{ .store = &store }, 0x0200_0000);
    try std.testing.expect(state.fault != null);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), state.fault.?.pc);
    try std.testing.expectEqualStrings("Unmapped", state.fault.?.detail);
}

test "CPU1WAITCR stalls and resumes live without resetting CPU1 from INITVTOR" {
    const cpu_ctrl = chip_root.periph.cpu_ctrl;
    const registry = chip_root.periph.registry;
    const reboot = chip_root.core.reboot;
    const CoreWindows = chip_root.core.windows.CoreWindows;
    const Hooks = struct {
        fn onPrime(_: *anyopaque, _: Guest, _: CoreWindows) anyerror!void {}
        fn onReset(_: *anyopaque) void {}
    };

    var store = try chip_root.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };

    var bus = registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    const div: u16 = 0;
    var rb_storage: reboot.Reboot = .{};
    var rb: ?*reboot.Reboot = &rb_storage;
    var ctrl: cpu_ctrl.CpuCtrl = .{};
    var slot: ?Guest = null;
    var dummy: u8 = 0;
    const w: Wiring = .{
        .bus = &bus,
        .dividers = &div,
        .reboot = &rb,
        .release = &ctrl,
        .cpu1 = &slot,
        .context = &dummy,
        .primeFn = Hooks.onPrime,
        .resetFn = Hooks.onReset,
    };

    var state: test_State = .{ .wiring = w, .held = true };

    // Held in reset until ACTCSR.ACT == 1 and CPUWAIT == 0.
    ctrl.write(cpu_ctrl.win_base + cpu_ctrl.regs.initvtor, 4, 0x2200_0400);
    ctrl.write(cpu_ctrl.win_base + cpu_ctrl.regs.waitcr, 1, cpu_ctrl.bits.cpuwait);
    ctrl.write(cpu_ctrl.win_base + cpu_ctrl.regs.actcsr, 2, cpu_ctrl.key.value | cpu_ctrl.bits.actreq);
    try std.testing.expect(state.paused(memory));
    try std.testing.expect(state.held);
    try std.testing.expect(!state.wait_stalled);
    try std.testing.expectEqual(@as(u32, 0), state.restarts);

    // Clearing CPUWAIT completes the initial release once.
    ctrl.write(cpu_ctrl.win_base + cpu_ctrl.regs.waitcr, 1, 0);
    try std.testing.expect(!state.paused(memory));
    try std.testing.expect(!state.held);
    try std.testing.expect(!state.wait_stalled);
    try std.testing.expect(state.unvectored);
    try std.testing.expectEqual(@as(u32, 1), state.restarts);
    state.unvectored = false;

    // Live halt via CPU1WAITCR = 1 stalls without re-entering reset.
    ctrl.write(cpu_ctrl.win_base + cpu_ctrl.regs.waitcr, 1, cpu_ctrl.bits.cpuwait);
    try std.testing.expect(state.paused(memory));
    try std.testing.expect(!state.held);
    try std.testing.expect(state.wait_stalled);
    try std.testing.expect(!state.unvectored);
    try std.testing.expectEqual(@as(u32, 1), state.restarts);

    // Clearing CPU1WAITCR = 0 resumes without calling leaveReset.
    ctrl.write(cpu_ctrl.win_base + cpu_ctrl.regs.waitcr, 1, 0);
    try std.testing.expect(!state.paused(memory));
    try std.testing.expect(!state.held);
    try std.testing.expect(!state.wait_stalled);
    try std.testing.expect(!state.unvectored);
    try std.testing.expectEqual(@as(u32, 1), state.restarts);
}

test {
    _ = second_wait;
}
