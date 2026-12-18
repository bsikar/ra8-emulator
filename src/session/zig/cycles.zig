//! Project slot progress for DWT cycle comparators without guest stop writes.
const std = @import("std");

const cycle_count = @import("../cycle_count.zig");
const dcb = @import("ra8_chip").periph.dcb;
const dwt = @import("ra8_chip").periph.dwt;
const stop_machine = @import("../stop_machine.zig");
const test_ra8_chip = @import("ra8_chip");
const test_session = @import("session.zig");
const zig_core = @import("core.zig");

const cyccnt_address: u32 = dwt.base + dwt.offsets.cyccnt;

pub const Clock = struct {
    count: cycle_count.Count = .{},
    slots: u64 = 0,

    /// Sample progress since the previous gap. Repeated calls at one gap,
    /// including resumes and budget returns, do not advance the counter.
    pub fn tick(self: *Clock, core: zig_core.ZigCore, machine: *stop_machine.Machine) void {
        const delta = core.cpu.slots -| self.slots;
        self.slots = core.cpu.slots;
        const control = core.readWord(dwt.base) catch 0;
        if (!machine.dwt.watchesCycles() or control & 1 == 0) {
            machine.dwt.cycles_primed = false;
            self.count.forget();
            return;
        }
        const stored = core.readWord(cyccnt_address) catch return;
        if (!self.count.known or self.count.base != stored) {
            self.count = .{ .base = stored, .known = true };
        } else self.count.ran +%= @truncate(delta);
        if (machine.dwt.cycleCounted(self.count.base +% self.count.ran)) |index| machine.onUnitMatch(index);
    }

    /// A debugger stop changes only debugger bookkeeping. Guest cycle and
    /// status words are advanced by the board or firmware-visible events.
    pub fn halted(self: *Clock, core: zig_core.ZigCore, machine: *stop_machine.Machine, why: stop_machine.Stop) void {
        _ = self;
        _ = core;
        if (why == .unit_break or why == .unit_watch) machine.dcb.latch(dfsrFor(why));
    }
};

/// The DFSR bits a halt records.
pub fn dfsrFor(stop: stop_machine.Stop) u32 {
    return switch (stop) {
        .breakpoint, .unit_break => dcb.dfsr_bits.bkpt,
        .watchpoint, .unit_watch => dcb.dfsr_bits.dwttrap,
        .stepped, .halt_requested, .history_start, .replay_failed => dcb.dfsr_bits.halted,
    };
}

const bus = test_ra8_chip.core.cpu.bus;
const Cpu = test_ra8_chip.core.cpu.cpu.Cpu;
const test_Machine = stop_machine.Machine;
const zig_session = test_session;

const test_cyccnt: u32 = 0xE000_1004;
const dfsr: u32 = 0xE000_ED30;

/// 64 bytes of RAM at address 0, plus the DWT_CYCCNT and DFSR words.
const Rig = struct {
    bytes: [64]u8 = @splat(0),
    cycles: u32 = 0,
    control: u32 = 1,
    dfsr: u32 = 0,

    fn view(self: *Rig) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn word(self: *Rig, address: u32) ?*u32 {
        if (address == test_cyccnt) return &self.cycles;
        if (address == 0xE000_1000) return &self.control;
        if (address == dfsr) return &self.dfsr;
        return null;
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        if (self.word(address)) |at| {
            if (into.len != 4) return bus.Error.Unmapped;
            std.mem.writeInt(u32, into[0..4], at.*, .little);
            return;
        }
        if (address + into.len > self.bytes.len) return bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
        const self: *Rig = @ptrCast(@alignCast(ctx));
        if (self.word(address)) |at| {
            if (from.len != 4) return bus.Error.Unmapped;
            at.* = std.mem.readInt(u32, from[0..4], .little);
            return;
        }
        if (address + from.len > self.bytes.len) return bus.Error.Unmapped;
        @memcpy(self.bytes[address..][0..from.len], from);
    }
};

// sp 0x40, reset 0x09 ; 0x08 e7fe b . : a loop that never stops on its own
fn rig() Rig {
    var r: Rig = .{};
    const image = [_]u8{ 0x40, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0xFE, 0xE7 };
    @memcpy(r.bytes[0..image.len], &image);
    return r;
}

/// COMP0 = `at`, FUNCTION0 = Cycle Counter match, debug event.
fn armCycles(machine: *test_Machine, at: u32) void {
    machine.dwt.trcena = true;
    _ = machine.dwt.write(0x20, at);
    _ = machine.dwt.write(0x28, 0x11);
}

test "grid strict disabled CYCCNT and repeated stop bookkeeping leave guest words unchanged" {
    var memory = rig();
    memory.control = 0;
    memory.dfsr = 0x10;
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine: test_Machine = .{};
    armCycles(&machine, 1);
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 100 };
    try std.testing.expect((try session.go(.cont)) == .count);
    try std.testing.expectEqual(@as(u64, 100), cpu.slots);
    try std.testing.expectEqual(@as(u32, 0), memory.cycles);
    try std.testing.expectEqual(@as(u32, 0x10), memory.dfsr);
    try std.testing.expect(!machine.dwt.cycles_primed);
    session.clock.halted(session.core, &machine, .stepped);
    session.clock.halted(session.core, &machine, .halt_requested);
    try std.testing.expectEqual(@as(u32, 0), memory.cycles);
    try std.testing.expectEqual(@as(u32, 0x10), memory.dfsr);
}

test "a Cycle Counter comparator stops the Zig core on the count it names" {
    var memory = rig();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    armCycles(&machine, 40);
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 1000 };
    const ended = try session.go(.cont);
    try std.testing.expectEqual(.unit_watch, std.meta.activeTag(ended.stop));
    try std.testing.expectEqual(@as(u64, 40), cpu.slots);
    try std.testing.expectEqual(@as(u32, 40), machine.dwt.cycles_seen);
    try std.testing.expectEqual(@as(u32, 4), machine.dcb.dfsr);
    try std.testing.expectEqual(@as(u32, 0), memory.cycles);
    try std.testing.expectEqual(@as(u32, 0), memory.dfsr);
}

test "without a Cycle Counter comparator a debugger break leaves guest status unchanged" {
    var memory = rig();
    var cpu: Cpu = .{ .bus = memory.view() };
    try cpu.reset(0);
    var machine = test_Machine{};
    var session: zig_session.ZigSession = .{ .core = .{ .cpu = &cpu }, .machine = &machine, .budget = 50 };
    try std.testing.expect((try session.go(.cont)) == .count);
    try std.testing.expectEqual(@as(u32, 0), memory.cycles);
    _ = try machine.addBreak(.{ .address = 0x08 });
    try std.testing.expectEqual(.breakpoint, std.meta.activeTag((try session.go(.cont)).stop));
    try std.testing.expectEqual(@as(u32, 0), memory.dfsr);
    try std.testing.expectEqual(@as(u32, 0), memory.cycles);
}
