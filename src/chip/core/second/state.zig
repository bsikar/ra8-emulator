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
    held: bool = false,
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

    /// Whether CPU1 sits in reset after a system reset. Once CPU0 releases
    /// it, its VTOR is primed through `memory` and it is marked unvectored.
    pub fn heldInReset(self: *State, memory: Guest) bool {
        const wiring = self.wiring orelse return self.held;
        if (wiring.reboot.*) |pending| {
            if (pending.performed != self.resets_seen) {
                self.resets_seen = pending.performed;
                self.held = true;
            }
        } else if (!wiring.hold_while_gated) {
            return self.held;
        }
        if (wiring.hold_while_gated and !wiring.releaseRunning()) self.held = true;
        if (self.held and wiring.releaseRunning()) self.leaveReset(memory, wiring.releaseInitVtor());
        return self.held;
    }

    fn leaveReset(self: *State, memory: Guest, initvtor: u32) void {
        const base = if (initvtor != 0) initvtor else self.vector_base;
        self.held = false;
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

test {
    _ = second_wait;
}
