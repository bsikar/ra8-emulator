//! The interrupt poll's shortcut (RA8EMU-318).
//!
//! `Cpu.run` asks its source what is pending before every instruction, and
//! on the board that answer costs a dozen reads of the NVIC and SCB through
//! the bus. Inside one stretch nothing can change it unless the core itself
//! touches peripheral or system space, takes an exception or returns from
//! one (the SDRAM aperture sits among the peripherals and is neither): the board's clocks and peripherals only move at
//! a stretch boundary.
//! So once the source has answered "nothing pending", that answer stands
//! until one of those happens or the next stretch starts.
//!
//! Give the core `bus()` and `source()` in place of the board's own, and let
//! `Cpu.run` call `stir` as each stretch starts.
const std = @import("std");

const bus_mod = @import("../bus.zig");
const Entry = @import("active.zig").Entry;
const external_port = @import("../memory/external_port.zig");
const latency = @import("latency.zig");
const nvic_registers = @import("../nvic_registers.zig");
const Source = @import("source.zig").Source;

const chip_root = @import("../../../root.zig");
const Fake_mod = @import("test_fake_source.zig");
const fixture = @import("test_ram.zig");

/// The first address of peripheral space. Everything below it is flash and
/// RAM, which never decides what is pending.
pub const peripheral_base: u32 = 0x4000_0000;

/// The SDRAM aperture or its Non-secure alias: RAM that sits above
/// `peripheral_base`. A framebuffer lives there, so a paint is a store per
/// pixel, and none of them decides what is pending either.
pub fn offChipRam(address: u32) bool {
    const base = external_port.Kind.sdram.base();
    const alias = external_port.sdram_alias_base;
    return (address >= base and address - base < external_port.sdram_max) or
        (address >= alias and address - alias < external_port.sdram_max);
}

/// Whether an access at `address` may have moved what is pending.
fn stirs(address: u32) bool {
    return address >= peripheral_base and !offChipRam(address);
}

/// The first address of the PPB. Reading the SCB or NVIC never changes what
/// is pending, so a read from here on leaves the answer standing; the poll
/// itself reads AIRCR and SHCSR every instruction (RA8EMU-418).
pub const ppb_base: u32 = 0xE000_0000;

/// ICER and ICPR, sixteen words each, and the SCS's Non-secure alias.
const icer: u32 = 0xE000_E180;
const icpr: u32 = 0xE000_E280;
const clear_span: u32 = 0x40;
const scs_alias_offset: u32 = 0x0002_0000;

/// What a poll's decision read outside the bus. A hush holds only while
/// this is unchanged: CPSIE, MSR BASEPRI or an exception entry or return
/// the source never heard about all move it (RA8EMU-437).
pub const Key = struct {
    primask: u32,
    basepri: u32,
    faultmask: u32,
    depth: usize,
    running: u16,

    fn same(self: Key, other: Key) bool {
        return self.primask == other.primask and self.basepri == other.basepri and
            self.faultmask == other.faultmask and self.depth == other.depth and self.running == other.running;
    }
};

pub const QuietSource = struct {
    /// The source that actually knows: the NVIC model on the board.
    inner: Source,
    /// The run's own bus, which `bus()` watches.
    memory: bus_mod.Bus,
    /// The last answer was "nothing pending" and nothing has stirred since.
    settled: bool = false,
    /// The source has answered and nothing has stirred since.
    answered: bool = false,
    /// Set by `hush`: the last poll could take nothing, under `key`.
    hushed: bool = false,
    /// The hush found nothing pending at all, so it holds whatever the key.
    clear: bool = false,
    key: Key = .{ .primask = 0, .basepri = 0, .faultmask = 0, .depth = 0, .running = 0 },
    /// ICER or ICPR may hold a write the NVIC source has not folded yet:
    /// set by a store to either, a latch, or `stirAll`, and cleared by the
    /// source once it folds (NvicSource.clear_due, RA8EMU-1120).
    clear_due: bool = true,
    /// Last CPU cycle observed by `dispatch.poll`, used to timestamp bus-level
    /// ISPR/ICSR pending writes and latches.
    last_cycle: u64 = 0,
    /// Bus-level pending timestamps recorded on ISPR/ICPR/ICSR writes and latches.
    pending_stamps: latency.PendingStamps = .{},

    pub fn source(self: *QuietSource) Source {
        return .{ .ctx = self, .vtable = &.{ .winner = winner, .taken = taken, .returned = returned } };
    }

    /// The run's bus, noticing every access that could pend or unpend.
    pub fn bus(self: *QuietSource) bus_mod.Bus {
        return .{
            .ctx = self,
            .vtable = &.{
                .read = read,
                .write = write,
                .latch = latch,
                .repeat = repeat,
                .peek = peek,
                .allowsExec = allowsExec,
                .touchesPeriph = touchesPeriph,
            },
            .direct = self.memory.direct,
            .lines = self.memory.lines,
            .register_state = self.memory.register_state,
            .miss = self.memory.miss,
            .tally = self.memory.tally,
        };
    }

    /// Forget the last answer: the next poll asks the inner source again.
    pub fn stir(self: *QuietSource) void {
        self.settled = false;
        self.answered = false;
        self.hushed = false;
    }

    /// As `stir`, for a change the core's own bus never saw (the debugger
    /// wrote state): the clear registers are folded again too.
    pub fn stirAll(self: *QuietSource) void {
        self.clear_due = true;
        self.stir();
    }

    /// The poll could take nothing: nothing pending (RA8EMU-429), or a
    /// pend that cannot preempt under `key` (RA8EMU-437). Until the next
    /// stir or a changed key it need not look again. Only an answered
    /// source hushes, so a pend found since the last stir is never held.
    pub fn hush(self: *QuietSource, key: Key, clear: bool) void {
        if (!self.answered) return;
        self.hushed = true;
        self.clear = clear;
        self.key = key;
    }

    /// True while the last hush stands for `key`. A clear hush stands for
    /// any key, so the caller may skip building it.
    pub fn holds(self: *const QuietSource, key: Key) bool {
        return self.hushed and (self.clear or self.key.same(key));
    }

    pub fn updateCycle(self: *QuietSource, cycle: u64) void {
        self.last_cycle = cycle;
    }

    pub fn takePendingCycle(self: *QuietSource, number: u9) ?u64 {
        return self.pending_stamps.take(number);
    }

    fn winner(ctx: *anyopaque, through: bus_mod.Bus) bus_mod.Error!?Entry {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        if (self.settled) return null;
        const found = try self.inner.winner(through);
        // The inner source's own reads went through `through` and stirred;
        // its answer is what settles.
        self.settled = found == null;
        self.answered = true;
        return found;
    }

    fn taken(ctx: *anyopaque, through: bus_mod.Bus, number: u9) bus_mod.Error!void {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        self.stir();
        return self.inner.taken(through, number);
    }

    fn returned(ctx: *anyopaque, through: bus_mod.Bus, number: u9) bus_mod.Error!void {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        self.stir();
        return self.inner.returned(through, number);
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus_mod.Error!void {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        if (stirs(address) and address < ppb_base) self.stir();
        return self.memory.read(address, into);
    }

    /// A repeat answers as the real bus does, so a watched poll on a
    /// peripheral still retires its trips (RA8EMU-602). Repeated reads stir
    /// as the reads themselves would; asking stirs nothing.
    /// An inspection forwards as a peek: it answers from state without a
    /// read, so it never stirs the answer a poll is resting on (RA8EMU-948).
    fn peek(ctx: *anyopaque, address: u32, into: []u8) bool {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        return self.memory.peek(address, into);
    }

    fn repeat(ctx: *anyopaque, address: u32, len: usize, times: u64) bool {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        if (!self.memory.repeat(address, len, times)) return false;
        if (times != 0 and stirs(address) and address < ppb_base) self.stir();
        return true;
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus_mod.Error!void {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        if (stirs(address)) self.stir();
        if (clearRegister(address)) self.clear_due = true;
        if (bytes.len == 4) {
            const value = std.mem.readInt(u32, bytes[0..4], .little);
            nvic_registers.notePendingWrite(&self.pending_stamps, address, value, self.last_cycle);
        }
        return self.memory.write(address, bytes);
    }

    fn latch(ctx: *anyopaque, address: u32, bits: u32) bus_mod.Error!void {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        self.stirAll();
        nvic_registers.notePendingWrite(&self.pending_stamps, address, bits, self.last_cycle);
        return self.memory.latch(address, bits);
    }

    fn allowsExec(ctx: *anyopaque, address: u32, len: usize) bool {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        return self.memory.allowsExec(address, len);
    }

    fn touchesPeriph(ctx: *anyopaque, address: u32, len: usize) ?bool {
        const self: *QuietSource = @ptrCast(@alignCast(ctx));
        return self.memory.touchesPeriph(address, len);
    }

    /// ICER or ICPR, in either copy of the SCS.
    fn clearRegister(address: u32) bool {
        const at = if (address >= ppb_base + scs_alias_offset) address - scs_alias_offset else address;
        return (at >= icer and at < icer + clear_span) or (at >= icpr and at < icpr + clear_span);
    }
};

// --- tests ---

const Fake = Fake_mod.Fake;

const test_bus = chip_root.core.cpu.bus;

const systick: chip_root.core.cpu.exception.active.Entry = .{ .number = 15, .priority = 0x80 };

const LatchProbe = struct {
    writes: u32 = 0,
    latches: u32 = 0,
    value: u32 = 0,

    fn view(self: *LatchProbe) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write, .latch = latch } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        _ = address;
        const self: *LatchProbe = @ptrCast(@alignCast(ctx));
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, self.value, .little);
        @memcpy(into, word[0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) test_bus.Error!void {
        _ = address;
        const self: *LatchProbe = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        var word: [4]u8 = @splat(0);
        @memcpy(word[0..bytes.len], bytes);
        self.value = std.mem.readInt(u32, &word, .little);
    }

    fn latch(ctx: *anyopaque, address: u32, bits: u32) test_bus.Error!void {
        _ = address;
        const self: *LatchProbe = @ptrCast(@alignCast(ctx));
        self.latches += 1;
        self.value |= bits;
    }
};

fn test_settled(ram: *fixture.Ram, fake: *Fake) QuietSource {
    fake.pending = null;
    return .{ .inner = fake.source(), .memory = ram.view() };
}

test "a nothing-pending answer stands until something stirs" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet = test_settled(&ram, &fake);
    const source = quiet.source();
    try std.testing.expect((try source.winner(quiet.bus())) == null);
    fake.pending = systick;
    try std.testing.expect((try source.winner(quiet.bus())) == null);
    quiet.stir();
    try std.testing.expectEqual(@as(u9, 15), (try source.winner(quiet.bus())).?.number);
}

test "a pending answer is never held" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = systick };
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = ram.view() };
    const source = quiet.source();
    try std.testing.expect((try source.winner(quiet.bus())) != null);
    fake.pending = null;
    try std.testing.expect((try source.winner(quiet.bus())) == null);
}

test "RAM traffic leaves it settled, a system-space store stirs it" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet = test_settled(&ram, &fake);
    const source = quiet.source();
    const memory = quiet.bus();
    _ = try source.winner(memory);
    fake.pending = systick;
    try memory.write(fixture.base + 0x200, &.{ 1, 2, 3, 4 });
    _ = try memory.readWord(fixture.base + 0x200);
    try std.testing.expect((try source.winner(memory)) == null);
    _ = try memory.readWord(fixture.scs + 0xD04);
    try std.testing.expect((try source.winner(memory)) == null);
    try memory.write(fixture.scs + 0x200, &.{ 0, 0, 0, 0 });
    try std.testing.expect((try source.winner(memory)) != null);
}

test "a peripheral read stirs it, an SCB read does not (RA8EMU-418)" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet = test_settled(&ram, &fake);
    const source = quiet.source();
    const memory = quiet.bus();
    _ = try source.winner(memory);
    fake.pending = systick;
    _ = try memory.readWord(fixture.scs + 0xD0C);
    _ = try memory.readWord(fixture.scs + 0xD24);
    try std.testing.expect((try source.winner(memory)) == null);
    try std.testing.expectError(test_bus.Error.Unmapped, memory.readWord(0x4000_0000));
    try std.testing.expect((try source.winner(memory)) != null);
}

test "SDRAM traffic leaves it settled, in the aperture and its Non-secure alias" {
    var probe: LatchProbe = .{};
    var fake: Fake = .{};
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = probe.view() };
    const source = quiet.source();
    const memory = quiet.bus();
    _ = try source.winner(memory);
    fake.pending = systick;
    for ([_]u32{ 0x6800_0000, 0x6FFF_FFFC, 0x7800_0000, 0x7FFF_FFFC }) |address| {
        try memory.write(address, &.{ 1, 2, 3, 4 });
        _ = try memory.readWord(address);
        try std.testing.expect((try source.winner(memory)) == null);
    }
    // The apertures either side still stir: peripherals below, OSPI above.
    try memory.write(0x67FF_FFFC, &.{ 1, 2, 3, 4 });
    try std.testing.expect((try source.winner(memory)) != null);
    fake.pending = null;
    _ = try source.winner(memory);
    fake.pending = systick;
    _ = try memory.readWord(0x8000_0000);
    try std.testing.expect((try source.winner(memory)) != null);
}

test "the bus it hands out reaches the run's memory" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet = test_settled(&ram, &fake);
    try quiet.bus().write(fixture.scs + 0xD04, &.{ 0, 0, 0, 0x10 });
    try std.testing.expectEqual(@as(u32, 0x1000_0000), ram.word(fixture.scs + 0xD04));
    try std.testing.expectEqual(@as(u32, 0x1000_0000), try quiet.bus().readWord(fixture.scs + 0xD04));
}

test "the bus it hands out preserves the direct-memory view" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet = test_settled(&ram, &fake);
    var flash = [_]u8{ 1, 2, 3, 4 };
    var direct: test_bus.DirectMemory = .{ .flash = &flash, .enabled = true };
    quiet.memory.direct = &direct;

    try std.testing.expect(quiet.bus().direct == &direct);
    try std.testing.expectEqual(@as(u32, 0x0403_0201), try quiet.bus().readWord(chip_root.core.memmap.mram_base));
}

test "taking or leaving an exception stirs and forwards" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet = test_settled(&ram, &fake);
    const source = quiet.source();
    _ = try source.winner(ram.view());
    try source.taken(ram.view(), 15);
    try std.testing.expect(!quiet.settled);
    _ = try source.winner(ram.view());
    try source.returned(ram.view(), 15);
    try std.testing.expect(!quiet.settled);
    try std.testing.expectEqual(@as(u32, 1), fake.taken);
    try std.testing.expectEqual(@as(?u9, 15), fake.last_returned);
}

test "each run of the core starts by stirring" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet = test_settled(&ram, &fake);
    var cpu = try fixture.boot(&ram);
    ram.putHalf(fixture.code, 0xBF00);
    cpu.quiet = &quiet;
    quiet.settled = true;
    _ = cpu.run(0);
    try std.testing.expect(!quiet.settled);
}

const unmasked: Key = .{ .primask = 0, .basepri = 0, .faultmask = 0, .depth = 0, .running = 0xFFFF };

test "hush only takes once answered, and a stir lifts it (RA8EMU-429)" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{};
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = ram.view() };
    quiet.hush(unmasked, true);
    try std.testing.expect(!quiet.holds(unmasked));
    _ = try quiet.source().winner(quiet.bus());
    quiet.hush(unmasked, true);
    try std.testing.expect(quiet.holds(unmasked));
    var masked = unmasked;
    masked.primask = 1;
    try std.testing.expect(quiet.holds(masked));
    try quiet.bus().write(fixture.scs + 0x200, &.{ 0, 0, 0, 0 });
    try std.testing.expect(!quiet.holds(unmasked));
    _ = try quiet.source().winner(quiet.bus());
    quiet.hush(unmasked, true);
    quiet.stir();
    try std.testing.expect(!quiet.holds(unmasked));
}

test "a masked pend hushes for its key only (RA8EMU-437)" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = systick };
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = ram.view() };
    var masked = unmasked;
    masked.primask = 1;
    try std.testing.expect((try quiet.source().winner(quiet.bus())) != null);
    quiet.hush(masked, false);
    try std.testing.expect(quiet.holds(masked));
    try std.testing.expect(!quiet.holds(unmasked));
    var deeper = masked;
    deeper.depth = 1;
    deeper.running = 3;
    try std.testing.expect(!quiet.holds(deeper));
    _ = try quiet.bus().readWord(fixture.scs + 0xD0C);
    try std.testing.expect(quiet.holds(masked));
    quiet.stir();
    try std.testing.expect(!quiet.holds(masked));
}

test "the wrapped bus preserves status latches" {
    var probe: LatchProbe = .{};
    var fake: Fake = .{};
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = probe.view() };
    try quiet.bus().latch(chip_root.core.memmap.scb.cfsr, 1 << 25);
    try std.testing.expectEqual(@as(u32, 1), probe.latches);
    try std.testing.expectEqual(@as(u32, 0), probe.writes);
    try std.testing.expectEqual(@as(u32, 1 << 25), probe.value);
}

const RepeatProbe = struct {
    allow: bool = true,
    times: u64 = 0,

    fn view(self: *RepeatProbe) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write, .repeat = repeat } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        _ = ctx;
        _ = address;
        @memset(into, 0);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) test_bus.Error!void {
        _ = ctx;
        _ = address;
        _ = bytes;
    }

    fn repeat(ctx: *anyopaque, address: u32, len: usize, times: u64) bool {
        _ = address;
        _ = len;
        const self: *RepeatProbe = @ptrCast(@alignCast(ctx));
        self.times += times;
        return self.allow;
    }
};

test "a repeat passes through to the real bus and stirs only when it reads" {
    var fake: Fake = .{};
    var probe: RepeatProbe = .{};
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = probe.view() };
    const source = quiet.source();
    try std.testing.expect((try source.winner(quiet.bus())) == null);
    try std.testing.expect(quiet.bus().repeat(0x5002_00C0, 4, 0));
    try std.testing.expect(quiet.settled);
    try std.testing.expect(quiet.bus().repeat(0x5002_00C0, 4, 7));
    try std.testing.expectEqual(@as(u64, 7), probe.times);
    try std.testing.expect(!quiet.settled);
    probe.allow = false;
    try std.testing.expect(!quiet.bus().repeat(0x5002_00C0, 4, 3));
}

test "a store to ICER or ICPR, in either SCS copy, marks the clear registers due" {
    var probe: LatchProbe = .{};
    var fake: Fake = .{};
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = probe.view() };
    const through = quiet.bus();
    const word = [_]u8{ 1, 0, 0, 0 };
    quiet.clear_due = false;
    try through.write(0xE000_E100, &word); // ISER
    try through.write(0xE000_E200, &word); // ISPR
    try std.testing.expect(!quiet.clear_due);
    try through.write(0xE000_E184, &word); // ICER1
    try std.testing.expect(quiet.clear_due);
    quiet.clear_due = false;
    try through.write(0xE002_E280, &word); // ICPR0, Non-secure alias
    try std.testing.expect(quiet.clear_due);
}

test "stirAll and a latch mark the clear registers due; a plain stir does not" {
    var probe: LatchProbe = .{};
    var fake: Fake = .{};
    var quiet: QuietSource = .{ .inner = fake.source(), .memory = probe.view() };
    quiet.clear_due = false;
    quiet.stir();
    try std.testing.expect(!quiet.clear_due);
    quiet.stirAll();
    try std.testing.expect(quiet.clear_due);
    quiet.clear_due = false;
    try quiet.bus().latch(0xE000_ED28, 1);
    try std.testing.expect(quiet.clear_due);
}
