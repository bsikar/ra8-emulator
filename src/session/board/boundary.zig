//! The board's boundary as the debugger's run passes it (RA8EMU-709).
//! Board.tick wants the guest events are pended on; under the debugger
//! that is CPU0's memory, the same guest a plain run ticks with. CPU1's
//! lines are re-pended by the boundary itself (events.rependOn).
//! A sleeping CPU0 may reach to the board's next edge (RA8EMU-767), as a
//! plain run's idle skip does (src/interfaces/cli/zig/run.zig asleepWidth).
const std = @import("std");

const backing = @import("ra8_board").external.backing;
const Board = @import("ra8_board").board.Board;
const board_edge = @import("ra8_board").boundary;
const board_power = @import("ra8_board").power;
const chip = @import("ra8_chip");
const chunk_clock = @import("../chunk_clock.zig");
const clocks = @import("ra8_chip").periph.clocks;
const Cpu = @import("ra8_chip").core.cpu.cpu.Cpu;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const Pending = @import("ra8_chip").core.cpu.cpu.systick_cut.Pending;
const quiet_due = @import("ra8_board").quiet_due;
const Reboot = @import("ra8_chip").core.reboot.Reboot;
const scheduler = @import("ra8_chip").core.scheduler;
const second_core = @import("ra8_chip").core.second.core;
const systick_bank = @import("ra8_chip").core.systick_bank;
const test_pacer = @import("../run/pacer.zig");
const test_pacing = @import("../run/pacing.zig");
const test_policy = @import("../run/policy.zig");
const test_ra8_board = @import("ra8_board");
const test_stop_machine = @import("../stop_machine.zig");
const zig_boundary = @import("../zig/boundary.zig");

pub const BoardBoundary = struct {
    board: *Board,
    core: Guest,
    cpu: ?*Cpu = null,
    reboot: ?*Reboot = null,
    timebase: clocks.Clocks = .{},
    ns_timebase: clocks.Clocks = .{ .words = systick_bank.non_secure_words },
    selected: ?*const u8 = null,
    second: ?*second_core.Second = null,
    second_memory: ?Guest = null,
    /// Told when the board takes a chunk, so events inside the next one are
    /// stamped with the board time they happened at (RA8EMU-1120).
    chunk: ?*chunk_clock.ChunkClock = null,
    saved: scheduler.State = .{},
    pair: ?*second_core.zig.run.Driver = null,
    cut: chip.core.cpu.cpu.systick_cut.Cut = .{},
    idle_skip: bool = true,

    pub fn hook(self: *BoardBoundary) zig_boundary.Boundary {
        const systicks = self.board.desc().primary().systicks;
        self.timebase.words.present = systicks >= 1;
        self.ns_timebase.words.present = systicks >= 2;
        self.cut.clocks = .{
            if (systicks >= 1) &self.timebase else null,
            if (systicks >= 2) &self.ns_timebase else null,
        };
        return .{
            .context = self,
            .tickFn = tick,
            .chunk = self.timebase.per_chunk,
            .sleepFn = asleep,
            .awakeFn = awake,
            .saved = &self.saved,
            .pair = self.pair,
            .cut = &self.cut,
            .store = self.core.store,
        };
    }

    /// An awake CPU0's width: up to a plain run's stretch, cut to the
    /// nearest edge `asleep` would wait for or the input script's next
    /// event, so each lands on its own boundary (RA8EMU-1120). A found RTT
    /// block drains per boundary, so it keeps `normal`, as do the cases
    /// `asleep` keeps it for.
    fn awake(context: *anyopaque, normal: u32) u32 {
        const self: *BoardBoundary = @ptrCast(@alignCast(context));
        return scheduler.stretch.width(normal, &self.edges(), self.idle_skip and self.wide());
    }

    /// CPU0 alone and selected, and no block moving per boundary.
    fn wide(self: *const BoardBoundary) bool {
        if (self.second != null) return false;
        return quiet_due.quietUntilDue(self.board);
    }

    /// Cycles to each edge a chunk must not cross; zero for none.
    fn edges(self: *const BoardBoundary) [6]u64 {
        const script = if (self.board.input_script.nextDue()) |at| self.board.time.base.cyclesUntil(at) else 0;
        return .{
            self.timebase.untilWrap(self.core),
            self.ns_timebase.untilWrap(self.core),
            board_edge.cyclesToDue(self.board),
            quiet_due.vsyncDue(self.board),
            quiet_due.gptDue(self.board),
            script,
        };
    }

    /// A sleeping CPU0's width: whole chunks to the nearest SysTick wrap of
    /// either bank, queued board event, vsync or GPT edge. Board time here
    /// is one cycle per instruction, so the edges need no scaling. CPU1
    /// bound or selected, or a block that moves per boundary, keeps `normal`.
    fn asleep(context: *anyopaque, normal: u32) u32 {
        return awake(context, normal);
    }

    fn tick(context: *anyopaque, instructions: u32) anyerror!void {
        const self: *BoardBoundary = @ptrCast(@alignCast(context));
        if (self.chunk) |chunk| chunk.handOver();
        if (self.cpu) |cpu| board_power.syncLowPower(self.board, cpu.waiting != null, self.core);
        const fabric = backing.fabricOf(self.core.store);
        const cpu0_stall = if (fabric) |unit| unit.takePending(.cpu0) else 0;
        const cpu1_stall = if (fabric) |unit| unit.takePending(.cpu1) else 0;
        const ethos_stall = if (fabric) |unit| unit.takePending(.ethos_u55) else 0;
        const cpu1_ran = if (self.pair) |pair| if (self.saved.cut) @as(u64, 0) else pair.last_ran else 0;
        const duration = @max(@max(instructions +| cpu0_stall, cpu1_ran +| cpu1_stall), ethos_stall);
        if (self.pair) |pair| pair.advanceTime(duration -| cpu1_ran);
        if (fabric) |unit| unit.setWall(unit.wall +| duration);
        var left = duration;
        var pending_cut = self.saved.cut_pending;
        while (left != 0) {
            const piece: u32 = @intCast(@min(left, std.math.maxInt(u32)));
            try charge(&self.timebase, &self.ns_timebase, self.core, piece, self.saved.cut, &pending_cut);
            try self.board.tickFrom(self.core, piece, .cpu0);
            left -= piece;
        }
        if (self.board.display.output.vsync) |*vsync| try vsync.settle(self.board.time.base.now());
        const pending = self.reboot orelse return;
        if (!pending.requested) return;
        const cpu = self.cpu orelse return error.NoRebootCore;
        pending.requested = false;
        pending.performed +%= 1;
        const retired = cpu.retired;
        try cpu.reset(pending.vector_base);
        self.board.clearIrqLatches();
        cpu.retired = retired;
    }
};

/// The cut's elapsed time belongs to the pre-instruction timers. The
/// triggering bank reads its old control and reload; the other stays live.
pub fn charge(
    timebase: *clocks.Clocks,
    ns_timebase: *clocks.Clocks,
    core: Guest,
    cycles: u32,
    cut: bool,
    pending: *Pending,
) !void {
    if (!cut) {
        try timebase.advance(core, cycles);
        return ns_timebase.advanceSysTick(core, cycles);
    }
    const prior: Prior = .{
        .core = core,
        .csr = if (pending.bank == .secure) timebase.words.csr else ns_timebase.words.csr,
        .reload = if (pending.bank == .secure) timebase.words.rvr else ns_timebase.words.rvr,
        .value = pending.old_reload,
        .control = pending.old_control,
        .counter = if (pending.bank == .secure) timebase.words.cvr else ns_timebase.words.cvr,
        .current = if (pending.current_written) &pending.old_current else null,
    };
    try timebase.advance(prior, cycles);
    try ns_timebase.advanceSysTick(prior, cycles);
}

/// One pre-instruction timer over the current guest words. Writes retain the
/// firmware's new control bits while applying the old interval's COUNTFLAG.
const Prior = struct {
    core: Guest,
    csr: u32,
    reload: u32,
    value: u32,
    control: u8,
    counter: u32,
    current: ?*u32,

    pub fn readWord(self: Prior, address: u32) !u32 {
        if (address == self.counter) if (self.current) |value| return value.*;
        if (address == self.reload) return self.value;
        if (address == self.csr) {
            const live = try self.core.readWord(address);
            return (live & ~(clocks.csr_enable | clocks.csr_tickint)) | self.control;
        }
        return self.core.readWord(address);
    }

    pub fn writeWord(self: Prior, address: u32, word: u32) !void {
        // Close advances the old interval, then the firmware's final CVR
        // store wins. Keep the intermediate value only for another piece
        // of this close; the saved pending state remains immutable.
        if (address == self.counter) if (self.current) |value| {
            value.* = word;
            return;
        };
        if (address == self.csr) {
            const live = try self.core.readWord(address);
            return self.core.writeWord(address, (live & ~clocks.csr_countflag) | (word & clocks.csr_countflag));
        }
        return self.core.writeWord(address, word);
    }
};

const test_self = @This();

const bus = chip.core.cpu.bus;
const test_Cpu = chip.core.cpu.cpu.Cpu;
const test_Board = test_ra8_board.board.Board;
const Machine = test_stop_machine.Machine;
const board_boundary = test_self;
const pacing = test_pacing;

test "cut tail successive charge pieces preserve final CVR and old wrap" {
    var store = try chip.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    const memory: chip.core.cpu.memory.guest.Guest = .{ .store = &store };
    var secure: clocks.Clocks = .{};
    var non_secure: clocks.Clocks = .{ .words = clocks.Words.non_secure };
    var pending: chip.core.cpu.cpu.systick_cut.Pending = .{
        .old_reload = 9,
        .old_control = 1,
        .old_current = 3,
        .current_written = true,
    };
    try memory.writeWord(secure.words.csr, 7);
    try memory.writeWord(secure.words.rvr, 4);
    try memory.writeWord(secure.words.cvr, 6);
    try board_boundary.charge(&secure, &non_secure, memory, 2, true, &pending);
    try std.testing.expectEqual(@as(u32, 1), pending.old_current);
    try std.testing.expectEqual(@as(u32, 6), try memory.readWord(secure.words.cvr));
    try board_boundary.charge(&secure, &non_secure, memory, 1, true, &pending);
    try std.testing.expectEqual(@as(u32, 0), pending.old_current);
    try std.testing.expectEqual(@as(u32, 6), try memory.readWord(secure.words.cvr));
    try std.testing.expectEqual(@as(u64, 1), secure.ticks);
    try std.testing.expectEqual(@as(u64, 0), secure.pends);
    try std.testing.expectEqual(@as(u32, 0x10007), try memory.readWord(secure.words.csr));
}

/// 64 bytes of RAM at address 0, the vector table first.
const Ram = struct {
    bytes: [64]u8,

    fn view(self: *Ram) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + from.len > self.bytes.len) return bus.Error.Unmapped;
        @memcpy(self.bytes[address..][0..from.len], from);
    }
};

// sp 0x40, reset 0x09 ; 0x08 nop ; 0x0A nop ; 0x0C nop ; 0x0E b 0x08
fn ram() Ram {
    var r: Ram = .{ .bytes = @as([64]u8, @splat(0)) };
    const image = [_]u8{
        0x40, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00,
        0x00, 0xBF, 0x00, 0xBF, 0x00, 0xBF, 0xFB, 0xE7,
    };
    @memcpy(r.bytes[0..image.len], &image);
    return r;
}

/// A wall clock that moves only when the pacer sleeps on it.
const FakeWall = struct {
    at: u64 = 0,

    fn clock(self: *FakeWall) test_pacer.Clock {
        return .{ .ctx = self, .nowFn = now, .sleepFn = sleep };
    }

    fn now(ctx: *anyopaque) u64 {
        const self: *FakeWall = @ptrCast(@alignCast(ctx));
        return self.at;
    }

    fn sleep(ctx: *anyopaque, ns: u64) void {
        const self: *FakeWall = @ptrCast(@alignCast(ctx));
        self.at += ns;
    }
};

test "a debugger run moves board time by what retired and paces it, across a speed change" {
    var store = try chip.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    const memory: chip.core.cpu.memory.guest.Guest = .{ .store = &store };
    var unit = test_Board.init(std.testing.allocator);
    defer unit.deinit();
    try test_ra8_board.wiring.attachBlocks(&unit, memory);
    // One instruction is a microsecond, so a chunk of 1000 is a millisecond.
    unit.time.base.setRate(1_000_000);
    var wall = FakeWall{};
    var asked: test_policy.RunPolicy = .{ .pacing = pacing.Pacing.start(wall.clock(), unit.time.base.now(), 250) };
    asked.attach(&unit);

    var code = ram();
    var cpu: test_Cpu = .{ .bus = code.view() };
    try cpu.reset(0);
    var machine = Machine{};
    machine.begin();
    var edge: board_boundary.BoardBoundary = .{ .board = &unit, .core = memory };
    var hook = edge.hook();
    hook.chunk = 1000;

    try std.testing.expect(try zig_boundary.run(.{ .cpu = &cpu }, &machine, 8000, null, null, hook) == .count);
    try std.testing.expectEqual(cpu.retired, unit.time.base.retired);
    try std.testing.expectEqual(@as(u64, 8 * std.time.ns_per_ms), unit.time.base.now());
    // 8 ms of board time at a quarter speed holds the wall to 32 ms.
    try std.testing.expectEqual(@as(u64, 32 * std.time.ns_per_ms), wall.at);

    const before = unit.time.base.now();
    asked.pacing.?.setSpeed(before, 5000);
    try std.testing.expectEqual(before, unit.time.base.now());
    try std.testing.expect(try zig_boundary.run(.{ .cpu = &cpu }, &machine, 10_000, null, null, hook) == .count);
    try std.testing.expectEqual(cpu.retired, unit.time.base.retired);
    try std.testing.expectEqual(@as(u64, 18 * std.time.ns_per_ms), unit.time.base.now());
    // 10 more ms at five times speed is 2 ms more wall.
    try std.testing.expectEqual(@as(u64, 34 * std.time.ns_per_ms), wall.at);
}
