//! CPU1's half of a --cpu zig run. CPU0 runs on its own store,
//! so CPU1 gets a store of its own that borrows CPU0's shared SRAM, and no
//! engine is opened for it; its `Second` only carries its run
//! state and units. The engine arm is gone. The Zig half reads
//! and writes only through CPU1's memory.Guest. The
//! instructions themselves run on CPU1's Zig core
//! (src/chip/core/second/zig/zig.zig), which takes one turn per CPU0 round. Turns
//! are sized by CPUCLK1 against CPUCLK0 (src/chip/core/rate.zig). CPU1's own timebase (its SysTick) advances by what it
//! ran.
const std = @import("std");

const clocks = @import("../../../periph/clocks.zig");
const cpu_mod = @import("../../cpu/cpu.zig");
const Guest = @import("../../cpu/memory/guest/guest.zig").Guest;
const loaded_image = @import("../../loaded_image.zig");
const memmap = @import("../../memmap.zig");
const second_core = @import("../core.zig");
const second_zig = @import("zig.zig");
const SecondZig = @import("zig.zig").SecondZig;
const Store = @import("../../cpu/memory/store.zig").Store;
const systick_bank = @import("../../systick_bank.zig");
const Wiring = @import("../wiring.zig").Wiring;

/// A latched turn survives debugger stops without consulting the divider again.
const Turn = struct {
    open: bool = false,
    share: u32 = 0,
    elapsed: u32 = 0,
    slots: u32 = 0,
    hz: u64 = clocks.timebase.default_hz,
};

pub const Driver = struct {
    second: second_core.Second,
    core: SecondZig,
    /// CPU1's Non-secure SysTick; `second.state.timebase` is its
    /// Secure one and keeps DWT_CYCCNT.
    ns_timebase: clocks.Clocks,
    /// CPU1's own store; `second`'s engine is never opened.
    /// Null only once `close` has dropped it.
    store: ?Store,
    /// The board wiring CPU1's store is handed to, so INTSELR events reach
    /// CPU1's NVIC and DTC1. Null before `open` and after
    /// `close`.
    wiring: ?Wiring,
    /// Fractional CPU1 cycles carried between fixed-cadence rounds.
    cycle_remainder: u64 = 0,
    /// CPU1 cycles charged by the last round, for the shared 1 ns wall clock
    ///.
    last_ran: u64 = 0,
    timebase_errors: u64 = 0,
    turn_state: Turn = .{},

    /// CPU1 from `image`, which the board's loader read, on `wiring`'s board,
    /// ready to take turns. `memory` is CPU0's store; CPU1 borrows its shared
    /// SRAM. Built in storage the caller holds: both halves keep pointers
    /// into it.
    pub fn open(self: *Driver, wiring: Wiring, image: loaded_image.Image, memory: Guest) !void {
        const lender = memory.store;
        self.ns_timebase = .{ .words = systick_bank.non_secure_words };
        self.store = null;
        self.wiring = null;
        self.cycle_remainder = 0;
        self.last_ran = 0;
        self.turn_state = .{};
        return self.openOwn(lender, wiring, image);
    }

    fn openOwn(self: *Driver, lender: *Store, wiring: Wiring, image: loaded_image.Image) !void {
        self.second = .{};
        self.store = try Store.init(lender);
        errdefer self.dropStore();
        const units = &self.second;
        const desc = wiring.core orelse return error.MissingCore;
        const owned_store = if (self.store) |*owned| owned else return error.NotOpen;
        const seeded = try second_zig.bringUp(&self.core, .{ .store = owned_store, .initiator = .cpu1 }, wiring, .{
            .partitions = &units.partitions,
            .regions = &units.regions,
            .guard = &units.guard,
            .control = &units.control,
            .clears = &units.clears,
        }, image);
        self.ns_timebase.words.present = desc.systicks >= 2;
        const initial_held = wiring.initial_hold and !wiring.releaseRunning();
        units.state = .{
            .written = seeded.written,
            .held = initial_held,
            .wait_stalled = !initial_held and wiring.releaseWaitStalled(),
            .vector_base = seeded.vector_base,
            .interrupts = .{
                .vector_base = seeded.vector_base,
                .irq_lines = desc.scs.irq_lines,
                .prio_bits = desc.scs.prio_bits,
                .systicks = desc.systicks,
            },
            .dividers = wiring.dividers,
            .wiring = wiring,
            .pc = self.core.cpu.regs.pc,
        };
        units.state.timebase.words.present = desc.systicks >= 1;
        if (wiring.reboot.*) |pending| units.state.resets_seen = pending.performed;
        self.handTo(wiring);
    }

    /// Give the board behind `wiring` CPU1's store, so events INTSELR routes to CPU1 pend
    /// CPU1's NVIC and run DTC1 (board/boundary.zig). A CPU1 reset keeps
    /// the same store, so the handle stays good until `close`.
    pub fn handTo(self: *Driver, wiring: Wiring) void {
        self.wiring = wiring;
        if (self.store) |*owned| {
            wiring.cpu1.* = .{ .store = owned };
        } else {
            wiring.cpu1.* = null;
        }
    }

    fn dropStore(self: *Driver) void {
        if (self.wiring) |wiring| wiring.cpu1.* = null;
        self.wiring = null;
        if (self.store) |*owned| owned.deinit();
        self.store = null;
    }

    pub fn close(self: *Driver) void {
        self.core.dropBlocks();
        self.dropStore();
    }

    /// CPU1's memory, for what reads it after the run.
    pub fn guest(self: *const Driver) Guest {
        return self.core.memory.asInitiator(.none);
    }

    fn held(self: *Driver) bool {
        return self.second.state.paused(self.core.memory);
    }

    /// CPU1's turn for one CPU0 round of `round` instructions. A core that
    /// has stopped stays stopped.
    pub fn round(self: *Driver, round_size: u32) void {
        self.roundAt(round_size, clocks.timebase.default_hz);
    }

    /// CPU1's turn with retired instructions charged at its running rate.
    pub fn roundAt(self: *Driver, round_size: u32, hz: u64) void {
        self.openTurn(round_size, hz);
        if (self.turn_state.open) _ = self.continueTurn(self.turn_state.share, null);
        self.closeTurn();
    }

    pub fn openTurn(self: *Driver, round_size: u32, hz: u64) void {
        if (self.turn_state.open) return;
        self.last_ran = 0;
        if (round_size == 0) return;
        const second = &self.second;
        if (second.state.fault != null or self.held()) return;
        if (second.state.unvectored) {
            second.state.unvectored = false;
            self.core.cpu.reset(second.state.vector_base) catch |err| {
                second.state.fault = .{ .pc = second.state.vector_base, .detail = @errorName(err) };
                return;
            };
            // Warm reset clears the seed written by leaveReset.
            self.core.cpu.bus.writeWord(memmap.scb.vtor, second.state.vector_base) catch |err| {
                second.state.fault = .{ .pc = second.state.vector_base, .detail = @errorName(err) };
                return;
            };
        }
        self.turn_state = .{ .open = true, .share = second.state.turn(round_size), .hz = hz };
        second.state.turns += 1;
    }

    fn continueTurn(self: *Driver, count: u64, target: ?u64) cpu_mod.Stop {
        if (!self.turn_state.open) return .count;
        const want = @min(count, self.turn_state.share -| self.turn_state.elapsed);
        const cpu = &self.core.cpu;
        const before = cpu.slots;
        const stopped = cpu.runToCount(want, target orelse cpu.slots +| want);
        const ran: u32 = @intCast(@min(cpu.slots -| before, std.math.maxInt(u32)));
        const elapsed: u32 = if (stopped == .count and cpu.waiting != null) @intCast(want) else ran;
        self.noteTurn(elapsed, ran);
        if (stopped != .count) self.second.state.fault = .{ .pc = cpu.regs.pc, .detail = @tagName(stopped) };
        return stopped;
    }

    pub fn noteTurn(self: *Driver, elapsed: u32, slots: u32) void {
        self.turn_state.elapsed +|= elapsed;
        self.turn_state.slots +|= slots;
    }

    pub fn closeTurn(self: *Driver) void {
        if (!self.turn_state.open) return;
        const second = &self.second;
        const turn = self.turn_state;
        second.state.ran +|= turn.slots;
        const value = @as(u128, turn.elapsed) * @as(u128, turn.hz) + self.cycle_remainder;
        self.cycle_remainder = @intCast(value % clocks.timebase.default_hz);
        const cycles: u64 = @intCast(@min(value / clocks.timebase.default_hz, std.math.maxInt(u64)));
        self.last_ran = cycles;
        self.advanceTime(cycles);
        second.state.pc = self.core.cpu.regs.pc;
        second.takeResetRequest(self.core.memory);
        self.turn_state = .{};
    }
    pub fn advanceTime(self: *Driver, cycles: u64) void {
        var left = cycles;
        while (left != 0) {
            const piece: u32 = @intCast(@min(left, std.math.maxInt(u32)));
            self.second.state.timebase.advance(self.core.memory, piece) catch {
                self.timebase_errors +%= 1;
            };
            self.ns_timebase.advanceSysTick(self.core.memory, piece) catch {
                self.timebase_errors +%= 1;
            };
            left -= piece;
        }
    }
};

test "Driver.noteTurn saturates counters and Range.size clamps extremes" {
    var driver: Driver = .{
        .second = .{},
        .core = undefined,
        .ns_timebase = .{},
        .store = null,
        .wiring = null,
        .turn_state = .{ .open = true, .share = 10, .elapsed = std.math.maxInt(u32) - 2, .slots = std.math.maxInt(u32) - 1 },
    };
    driver.noteTurn(10, 10);
    try std.testing.expectEqual(std.math.maxInt(u32), driver.turn_state.elapsed);
    try std.testing.expectEqual(std.math.maxInt(u32), driver.turn_state.slots);

    const inverted: loaded_image.Range = .{ .base = 0x2000, .end = 0x1000 };
    try std.testing.expectEqual(@as(u32, 0), inverted.size());
    const full4g: loaded_image.Range = .{ .base = 0, .end = 0x1_0000_0000 };
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), full4g.size());
}
