//! A loop whose trip changes nothing retires at once (RA8EMU-463).
//!
//! RA8EMU-450 skips NOP/B park loops. Idle loops that poll memory, such as
//! ThreadX's __tx_ts_wait (cpsid i; ldr; str; cbnz; cpsie i; b), touch RAM
//! and PRIMASK, so that test refuses them. Here the core watches one trip
//! from a calm loop head (park.calmHead): every instruction still steps and
//! polls as usual, but the data bus goes through a recorder. Back at the head,
//! if the registers, FP state, banked registers, exclusive monitor, event
//! register and active exceptions all equal their values when the trip
//! started, and every store wrote the bytes already there, the next trip
//! starts from the same state and memory, so every one after it is the same.
//! `run` then retires the whole trips that fit, as 450 does.
//!
//! A peripheral read spoils the trip unless the bus says it repeats: a
//! contended IPC semaphore answers the same until the other core releases
//! it, which it can only do at a stretch boundary (RA8EMU-595). Those reads
//! are kept and, on a skip, counted once per retired trip, so the run report
//! reads as if each was made. Any other access outside flash or RAM (a
//! peripheral could answer differently next time), a trip longer than
//! `max_trip`, or a head that stops being calm
//! ends the watch with no skip. A loop that fails waits `backoff` arrivals
//! before it is watched again, so a counting loop costs one slow trip in
//! that many. The wait is kept with the head's block (block.zig), one for
//! every head: code that passes one calm head after another, as any
//! straight run of blocks does, would otherwise be watched at every one,
//! each miss forgetting the last.
//!
//! A trip that only moves R0..R12 and whole RAM words is handed to
//! counted_trip.zig instead (RA8EMU-602): a bounded poll that counts its
//! tries retires the trips its bound allows once two trips moved the same.
const Banked = @import("../banked.zig").Banked;
const bus = @import("bus.zig");
const Cpu = @import("cpu.zig").Cpu;
const FpState = @import("fpu/state.zig").State;
const memmap = @import("../memmap.zig");

const std = @import("std");

const chip_root = @import("../../root.zig");
const Fake_mod = @import("exception/test_fake_source.zig");
const fixture = @import("exception/test_ram.zig");
const test_latch_bus = @import("test_latch_bus.zig");

const Active = @import("exception/all.zig").active.Active;
const block_cache = @import("block/cache.zig");
const counted = @import("counted/trip.zig");
pub const park = @import("park.zig");
const Regs = @import("regs.zig").Regs;
const td = @import("trip_decode.zig");

const max_trip: u32 = 64;
const backoff: u16 = 256;
/// Repeatable peripheral reads one trip may make.
const max_repeats: usize = 4;

const Repeat = struct { address: u32, len: usize };

/// What one trip may not change.
const Snapshot = struct {
    regs: Regs,
    fp: FpState,
    banked: Banked,
    active: Active,
    exclusive: ?u32,
    event: bool,

    fn take(cpu: *const Cpu) Snapshot {
        return .{
            .regs = cpu.regs,
            .fp = cpu.fp,
            .banked = cpu.banked,
            .active = cpu.active,
            .exclusive = cpu.exclusive,
            .event = cpu.event,
        };
    }

    /// Field by field: the padding between fields holds no value.
    fn same(self: *const Snapshot, cpu: *const Cpu) bool {
        return bytesEqual(&self.regs, &cpu.regs) and bytesEqual(&self.fp, &cpu.fp) and
            bytesEqual(&self.banked, &cpu.banked) and bytesEqual(&self.active, &cpu.active) and
            self.exclusive == cpu.exclusive and self.event == cpu.event;
    }

    /// Everything but R0..R12 unchanged: what a counted trip may move.
    fn sameButLow(self: *const Snapshot, cpu: *const Cpu) bool {
        var regs = cpu.regs;
        regs.low = self.regs.low;
        return std.meta.eql(self.regs, regs) and bytesEqual(&self.fp, &cpu.fp) and
            bytesEqual(&self.banked, &cpu.banked) and bytesEqual(&self.active, &cpu.active) and
            self.exclusive == cpu.exclusive and self.event == cpu.event;
    }
};

pub const Watch = struct {
    on: bool = false,
    head: u32 = 0,
    steps: u32 = 0,
    /// An access left flash and RAM, or a store no recorder can follow.
    spoiled: bool = false,
    /// A store changed a RAM word this trip.
    changed: bool = false,
    inner: bus.Bus = undefined,
    before: Snapshot = undefined,
    repeated: [max_repeats]Repeat = undefined,
    repeats: usize = 0,
    rec: counted.Recorder = .{},
    /// `run` retired whole trips of a loop that changes nothing and has taken
    /// no exception since, so the core sits parked on it (RA8EMU-1120).
    parked: bool = false,

    /// Called before each instruction `run` executes: instructions to retire
    /// at once from the PC, or 0 to step as usual.
    pub fn observe(self: *Watch, cpu: *Cpu, left: u64) u64 {
        const pc = cpu.regs.pc;
        if (!self.on) {
            self.begin(cpu);
            return 0;
        }
        if (pc != self.head) {
            self.steps += 1;
            if (self.steps > max_trip or self.spoiled) {
                self.miss(cpu);
                return 0;
            }
            self.record(cpu);
            return 0;
        }
        return self.observeHead(cpu, left);
    }

    fn observeHead(self: *Watch, cpu: *Cpu, left: u64) u64 {
        const trip: u64 = self.steps;
        if (self.spoiled or trip == 0 or park.calmHead(cpu) == null) return self.missed(cpu);
        if (!self.changed and self.before.same(cpu)) {
            self.drop(cpu);
            if (left < trip) return 0;
            self.parked = true;
            return self.retire(left / trip) * trip;
        }
        if (!self.before.sameButLow(cpu)) return self.missed(cpu);
        return switch (self.rec.atHead(&cpu.regs, self.inner)) {
            .refuse => self.missed(cpu),
            .again => {
                self.next(cpu);
                return 0;
            },
            .retire => |bound| {
                const trips = @min(bound, left / trip);
                if (trips != 0) self.rec.apply(&cpu.regs, self.inner, trips) catch return self.missed(cpu);
                self.drop(cpu);
                // A bounded poll leaves its loop once the bound runs out.
                self.parked = false;
                return self.retire(trips) * trip;
            },
        };
    }

    /// Counts the trip's repeatable reads once per retired trip.
    fn retire(self: *Watch, trips: u64) u64 {
        if (trips == 0) return 0;
        for (self.repeated[0..self.repeats]) |one| {
            _ = self.inner.repeat(one.address, one.len, trips);
        }
        return trips;
    }

    fn missed(self: *Watch, cpu: *Cpu) u64 {
        self.miss(cpu);
        return 0;
    }

    /// A new trip from the head, for the recorder.
    fn next(self: *Watch, cpu: *Cpu) void {
        self.steps = 1;
        self.changed = false;
        self.repeats = 0;
        self.before = Snapshot.take(cpu);
        self.record(cpu);
    }

    /// The instruction at the PC, as the step about to run fetches it.
    fn record(self: *Watch, cpu: *const Cpu) void {
        const pc = cpu.regs.pc;
        const hw1 = self.inner.readHalf(pc) catch return self.spoil();
        const hw2 = if (td.wide(hw1)) self.inner.readHalf(pc +% 2) catch return self.spoil() else 0;
        self.rec.step(&cpu.regs, hw1, hw2);
    }

    fn spoil(self: *Watch) void {
        self.spoiled = true;
    }

    /// Asked before the read runs, so a free semaphore (which the read
    /// would take) is refused.
    fn note(self: *Watch, address: u32, len: usize) void {
        if (self.repeats == max_repeats or !self.inner.repeat(address, len, 0)) {
            self.spoiled = true;
            return;
        }
        self.repeated[self.repeats] = .{ .address = address, .len = len };
        self.repeats += 1;
    }

    fn begin(self: *Watch, cpu: *Cpu) void {
        const found = park.calmHead(cpu) orelse return;
        if (park.tripLength(found) != null) return; // 450's cheaper path
        if (found.miss_wait != 0) {
            found.miss_wait -= 1;
            return;
        }
        // The head instruction is the trip's first.
        self.* = .{ .on = true, .head = found.start, .steps = 1, .inner = cpu.bus, .before = Snapshot.take(cpu) };
        cpu.bus = .{
            .ctx = self,
            .vtable = &vtable,
            .gate = self.inner.gate,
            .miss = self.inner.miss,
            .tally = self.inner.tally,
            .lines = self.inner.lines,
            .register_state = self.inner.register_state,
        };
        self.rec.start(&cpu.regs);
        self.record(cpu);
    }

    fn miss(self: *Watch, cpu: *Cpu) void {
        const head = self.head;
        self.drop(cpu);
        const cache = cpu.blocks orelse return;
        const formed = &cache.blocks[(head >> 1) & (block_cache.slots - 1)];
        if (formed.len != 0 and formed.start == head) formed.miss_wait = backoff;
    }

    /// The interrupt poll reads the SCS for the core, not for the trip, so it
    /// runs on the real bus: its reads are no reason to stop watching.
    pub fn lend(self: *Watch, cpu: *Cpu) bool {
        if (!self.on) return false;
        cpu.bus = self.inner;
        return true;
    }

    /// Back on the recorder after the poll, unless it took an exception: a
    /// trip an exception interrupts is not watched on.
    pub fn reclaim(self: *Watch, cpu: *Cpu, lent: bool, taken: bool) void {
        if (taken) self.parked = false;
        if (!lent) return;
        if (taken) return self.miss(cpu);
        cpu.bus = .{
            .ctx = self,
            .vtable = &vtable,
            .gate = self.inner.gate,
            .miss = self.inner.miss,
            .tally = self.inner.tally,
            .lines = self.inner.lines,
            .register_state = self.inner.register_state,
        };
    }

    /// Put the real bus back. `run` calls this on every way out.
    pub fn drop(self: *Watch, cpu: *Cpu) void {
        if (!self.on) return;
        cpu.bus = self.inner;
        self.on = false;
    }

    const vtable = bus.Bus.VTable{ .read = read, .write = write, .latch = latch };

    /// A fault status bit the core raises mid-trip. Forwarded as a latch, not
    /// a store, so a write-one-to-clear word keeps it (RA8EMU-634); the trip
    /// is spoiled, since a fault is no part of a loop that changes nothing.
    fn latch(ctx: *anyopaque, address: u32, bits: u32) bus.Error!void {
        const self: *Watch = @ptrCast(@alignCast(ctx));
        self.spoiled = true;
        return self.inner.latch(address, bits);
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Watch = @ptrCast(@alignCast(ctx));
        if (!readable(address, into.len)) self.note(address, into.len);
        return self.inner.read(address, into);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *Watch = @ptrCast(@alignCast(ctx));
        var old: [16]u8 = undefined;
        if (!writable(address, bytes.len) or bytes.len > old.len) {
            self.spoiled = true;
        } else {
            try self.inner.read(address, old[0..bytes.len]);
            if (!std.mem.eql(u8, old[0..bytes.len], bytes)) try self.change(address, bytes.len);
        }
        return self.inner.write(address, bytes);
    }

    /// A store inside one aligned RAM word changes it: the recorder keeps
    /// the word's value before the trip's first change.
    fn change(self: *Watch, address: u32, len: usize) bus.Error!void {
        const aligned = address & ~@as(u32, 3);
        if (address - aligned + len > 4) return self.spoil();
        self.rec.store(aligned, try self.inner.readWord(aligned));
        self.changed = true;
    }
};

fn bytesEqual(a: anytype, b: @TypeOf(a)) bool {
    return std.mem.eql(u8, std.mem.asBytes(a), std.mem.asBytes(b));
}

fn within(address: u32, len: usize, base: u32, end: u32) bool {
    return address >= base and address < end and len <= end - address;
}

/// RAM: what only the core and stretch-boundary agents change.
pub fn writable(address: u32, len: usize) bool {
    const ns = memmap.ns_offset;
    return within(address, len, memmap.dtcm_base, memmap.dtcm_end) or
        within(address, len, memmap.dtcm_base + ns, memmap.dtcm_end + ns) or
        within(address, len, memmap.sram_base, memmap.sram_end) or
        within(address, len, memmap.ns_sram_base, memmap.ns_sram_end);
}

/// RAM and code flash: what a trip may read and see the same next time.
pub fn readable(address: u32, len: usize) bool {
    return writable(address, len) or
        within(address, len, memmap.mram_base, memmap.mram_end) or
        within(address, len, memmap.ns_mram_base, memmap.ns_mram_end);
}

test "an idle __tx_ts_wait retires whole trips at once and ends where stepping would" {
    var rig: Rig = .{};
    try rig.init(&ts_wait);
    defer rig.deinit();
    try std.testing.expectEqual(Stop.count, rig.cpu.run(1003));
    var ram: fixture.Ram = .{};
    const stepped = try plain(&ram, &ts_wait, 1003);
    try std.testing.expectEqual(stepped.retired, rig.cpu.retired);
    try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(&stepped.regs), std.mem.asBytes(&rig.cpu.regs)));
    // Stepped, the loop would start its two blocks about 330 times.
    try std.testing.expect(rig.cache.reused < 16);
}

test "the real bus is back once run returns" {
    var rig: Rig = .{};
    try rig.init(&ts_wait);
    defer rig.deinit();
    const before = rig.cpu.bus;
    _ = rig.cpu.run(3);
    try std.testing.expectEqual(before.ctx, rig.cpu.bus.ctx);
    try std.testing.expectEqual(before.vtable, rig.cpu.bus.vtable);
    try std.testing.expect(!rig.cpu.trip.on);
}

test "a ready flag ends the wait on the next trip" {
    var rig: Rig = .{};
    try rig.init(&ts_wait);
    defer rig.deinit();
    rig.ram.putWord(flag, 7);
    try std.testing.expectEqual(Stop.count, rig.cpu.run(20));
    try std.testing.expectEqual(fixture.code + 12, rig.cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 7), rig.ram.word(copy));
}

test "a trip that changes a register is stepped" {
    var rig: Rig = .{};
    try rig.init(&count_loop);
    defer rig.deinit();
    try std.testing.expectEqual(Stop.count, rig.cpu.run(1000));
    try std.testing.expectEqual(@as(u64, 1000), rig.cpu.retired);
    try std.testing.expectEqual(@as(u32, 500), rig.cpu.regs.get(3));
}

test "a trip that stores a new value is stepped" {
    var rig: Rig = .{};
    try rig.init(&store_loop);
    defer rig.deinit();
    try std.testing.expectEqual(Stop.count, rig.cpu.run(999));
    try std.testing.expectEqual(@as(u32, 333), rig.cpu.regs.get(3));
    try std.testing.expectEqual(@as(u32, 333), rig.ram.word(copy));
}

test "a pending interrupt is still taken" {
    var rig: Rig = .{};
    try rig.init(&ts_wait);
    defer rig.deinit();
    _ = rig.cpu.run(50);
    rig.fake.pending = .{ .number = 11, .priority = 0 };
    rig.quiet.stir();
    _ = rig.cpu.run(100);
    try std.testing.expectEqual(@as(u32, 1), rig.fake.taken);
}

test "only RAM is writable, flash is readable too, and address zero is neither" {
    try std.testing.expect(fixed_trip.writable(0x2000_0000, 4));
    try std.testing.expect(fixed_trip.writable(0x2200_0010, 4));
    try std.testing.expect(!fixed_trip.writable(0x2000_FFFE, 4));
    try std.testing.expect(!fixed_trip.writable(0x0200_0000, 4));
    try std.testing.expect(fixed_trip.readable(0x0200_0000, 4));
    try std.testing.expect(!fixed_trip.readable(0x0000_0100, 2));
    try std.testing.expect(!fixed_trip.readable(0x4000_0000, 4));
    try std.testing.expect(!fixed_trip.readable(0xE000_E010, 4));
}

/// A peripheral word that reads zero and counts every read: a semaphore
/// held by the other core. `repeats` says whether its bus offers RA8EMU-595's
/// repeat; without it every trip is stepped.
const Held = struct {
    inner: chip_root.core.cpu.bus.Bus,
    reads: u64 = 0,

    const at: u32 = 0x4040_0000;
    const with = chip_root.core.cpu.bus.Bus.VTable{ .read = read, .write = write, .repeat = repeat };
    const without = chip_root.core.cpu.bus.Bus.VTable{ .read = read, .write = write };

    fn view(self: *Held, repeats: bool) chip_root.core.cpu.bus.Bus {
        return .{ .ctx = self, .vtable = if (repeats) &with else &without };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) chip_root.core.cpu.bus.Error!void {
        const self: *Held = @ptrCast(@alignCast(ctx));
        if (address != at) return self.inner.read(address, into);
        self.reads += 1;
        @memset(into, 0);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) chip_root.core.cpu.bus.Error!void {
        const self: *Held = @ptrCast(@alignCast(ctx));
        return self.inner.write(address, bytes);
    }

    fn repeat(ctx: *anyopaque, address: u32, len: usize, times: u64) bool {
        const self: *Held = @ptrCast(@alignCast(ctx));
        _ = len;
        if (address != at) return false;
        self.reads += times;
        return true;
    }
};

const Spun = struct { retired: u64, reads: u64, reused: u64, pc: u32 };

fn spin(repeats: bool) !Spun {
    var rig: Rig = .{};
    try rig.init(&ts_wait);
    defer rig.deinit();
    var held: Held = .{ .inner = rig.cpu.bus };
    rig.cpu.bus = held.view(repeats);
    rig.cpu.regs.set(2, Held.at);
    try std.testing.expectEqual(Stop.count, rig.cpu.run(1003));
    return .{ .retired = rig.cpu.retired, .reads = held.reads, .reused = rig.cache.reused, .pc = rig.cpu.regs.pc };
}

test "a spin on a repeatable peripheral read retires at once and counts every read" {
    const skipped = try spin(true);
    const stepped = try spin(false);
    try std.testing.expectEqual(stepped.retired, skipped.retired);
    try std.testing.expectEqual(stepped.reads, skipped.reads);
    try std.testing.expectEqual(stepped.pc, skipped.pc);
    try std.testing.expect(stepped.reads > 100);
    try std.testing.expect(skipped.reused < 16);
}

test "a peripheral read the bus cannot repeat still spoils the trip" {
    const stepped = try spin(false);
    try std.testing.expect(stepped.reused > 100);
}

// head: adds r3, #1; cmp r3, r4; bls head; done: b done. A bounded count.
const bounded_loop = [_]u16{ 0x3301, 0x42A3, 0xD9FC, 0xE7FE };

// head: ldr r3, [r0]; adds r3, #1; str r3, [r0]; cmp r3, r4; bls head;
// done: b done. The count kept in a RAM word, as internal_ns_ipc_recv does.
const word_loop = [_]u16{ 0x6803, 0x3301, 0x6003, 0x42A3, 0xD9FA, 0xE7FE };

const Counted = struct { retired: u64, pc: u32, r3: u32, word: u32, reused: u64 };

fn counting(code: []const u16, limit: u32, budget: u64, shortcut: bool) !Counted {
    var rig: Rig = .{};
    try rig.init(code);
    defer rig.deinit();
    if (!shortcut) {
        rig.cpu.quiet = null;
        rig.cpu.blocks = null;
    }
    rig.cpu.regs.set(4, limit);
    try std.testing.expectEqual(Stop.count, rig.cpu.run(budget));
    return .{
        .retired = rig.cpu.retired,
        .pc = rig.cpu.regs.pc,
        .r3 = rig.cpu.regs.get(3),
        .word = rig.ram.word(copy),
        .reused = rig.cache.reused,
    };
}

test "a bounded count retires the trips before its bound and ends where stepping would" {
    for ([_]u32{ 7, 3000 }) |limit| {
        for ([_]u64{ 50, 9001 }) |budget| {
            const fast = try counting(&bounded_loop, limit, budget, true);
            const slow = try counting(&bounded_loop, limit, budget, false);
            try std.testing.expectEqual(slow.retired, fast.retired);
            try std.testing.expectEqual(slow.pc, fast.pc);
            try std.testing.expectEqual(slow.r3, fast.r3);
        }
    }
    // Stepped, 3000 trips would start the loop's block about 3000 times.
    try std.testing.expect((try counting(&bounded_loop, 3000, 9001, true)).reused < 64);
}

test "a count kept in a RAM word moves on with the word" {
    for ([_]u64{ 60, 12_001 }) |budget| {
        const fast = try counting(&word_loop, 2500, budget, true);
        const slow = try counting(&word_loop, 2500, budget, false);
        try std.testing.expectEqual(slow.retired, fast.retired);
        try std.testing.expectEqual(slow.pc, fast.pc);
        try std.testing.expectEqual(slow.r3, fast.r3);
        try std.testing.expectEqual(slow.word, fast.word);
    }
    try std.testing.expect((try counting(&word_loop, 2500, 12_001, true)).reused < 64);
}

test "the poll borrows the real bus only from a watch that is on" {
    var rig: Rig = .{};
    try rig.init(&bounded_loop);
    defer rig.deinit();
    const before = rig.cpu.bus;
    try std.testing.expect(!rig.cpu.trip.lend(&rig.cpu));
    rig.cpu.trip.reclaim(&rig.cpu, false, true);
    try std.testing.expectEqual(before.ctx, rig.cpu.bus.ctx);
    try std.testing.expect(!rig.cpu.trip.on);
}

test "a fault latched mid-trip reaches the bus as a latch and spoils the trip" {
    var under = test_latch_bus.Latches{};
    var cpu: test_Cpu = .{ .bus = under.view() };
    var watch = fixed_trip.Watch{ .on = true, .inner = under.view() };
    watch.reclaim(&cpu, true, false);
    try cpu.bus.latch(0xE000_ED28, 1 << 25);
    try std.testing.expectEqual(@as(u32, 1 << 25), under.latched);
    try std.testing.expectEqual(@as(u32, 0), under.writes);
    try std.testing.expect(watch.spoiled);
}

test "a refused post-indexed load through the trip bus takes a precise BusFault" {
    var rig: Rig = .{};
    try rig.init(&.{ 0xF852, 0x1B04, 0xBF00 });
    defer rig.deinit();

    const bus_handler = fixture.base + 0x1E0;
    rig.ram.putWord(fixture.base + 3 * 4, (fixture.base + 0x1C0) | 1);
    rig.ram.putWord(fixture.base + 5 * 4, bus_handler | 1);
    rig.ram.putWord(test_memmap.scb.shcsr, 1 << 17);
    var miss: u32 = 0xFFFF_FFFF;
    var tally: bus_fault.Tally = .{};
    rig.cpu.bus.miss = &miss;
    rig.cpu.bus.tally = &tally;
    rig.cpu.regs.set(1, 0xCAFE_F00D);
    rig.cpu.regs.set(2, fixture.base + 0x200);

    _ = rig.cache.next(rig.cpu.bus, rig.cpu.profile, fixture.code);
    rig.quiet.settled = true;
    try std.testing.expectEqual(@as(u64, 0), rig.cpu.trip.observe(&rig.cpu, 1));
    try std.testing.expect(rig.cpu.trip.on);
    rig.cpu.regs.set(2, 0);
    try std.testing.expectEqual(@as(?Stop, null), rig.cpu.step());

    try std.testing.expectEqual(bus_handler, rig.cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 5), rig.cpu.regs.xpsr & 0x1FF);
    try std.testing.expectEqual(
        status.Cause.preciserr.bit() | status.Cause.bfarvalid.bit(),
        rig.ram.word(test_memmap.scb.cfsr),
    );
    try std.testing.expectEqual(@as(u32, 0), rig.ram.word(test_memmap.scb.bfar));
    try std.testing.expectEqual(fixture.code, rig.ram.word(fixture.msp_top - 8));
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), rig.cpu.regs.get(1));
    try std.testing.expectEqual(@as(u32, 0), rig.cpu.regs.get(2));
    try std.testing.expectEqual(bus_fault.Tally{ .raised = 1 }, tally);
}

// a: ldr r1, [r2]; b b. b: ldr r3, [r2]; b a. With R2 on the SCS neither
// trip is one the watch can follow: a read outside flash and RAM spoils it.
const two_heads = [_]u16{ 0x6811, 0xE7FF, 0x6813, 0xE7FB };

// ldr r1, [r2]; b back.
const spoiled_loop = [_]u16{ 0x6811, 0xE7FD };

/// The arrivals the block formed at `head` still waits; none for no block.
fn waitAt(cache: *const BlockCache, head: u32) u16 {
    const formed = &cache.blocks[(head >> 1) & (chip_root.core.cpu.decode.block_cache.slots - 1)];
    return if (formed.len != 0 and formed.start == head) formed.miss_wait else 0;
}

test "each head that missed waits on its own, and the run ends where stepping would" {
    var rig: Rig = .{};
    try rig.init(&two_heads);
    defer rig.deinit();
    rig.cpu.regs.set(2, fixture.scs + 0xD04);
    // 150 trips of four instructions. The first forms the blocks, the
    // second is watched from each head in turn and misses at both.
    try std.testing.expectEqual(Stop.count, rig.cpu.run(600));
    try std.testing.expectEqual(@as(u64, 600), rig.cpu.retired);
    try std.testing.expectEqual(fixture.code, rig.cpu.regs.pc);
    // 148 trips later both still wait, neither having made the watch
    // forget the other.
    try std.testing.expectEqual(fixed_trip.backoff - 148, waitAt(rig.cache, fixture.code));
    try std.testing.expectEqual(fixed_trip.backoff - 148, waitAt(rig.cache, fixture.code + 4));
    try std.testing.expect(!rig.cpu.trip.on);
}

test "a head's wait runs out and it is watched again" {
    var rig: Rig = .{};
    try rig.init(&spoiled_loop);
    defer rig.deinit();
    rig.cpu.regs.set(2, fixture.scs + 0xD04);
    // The first trip forms the block, the second is watched and misses,
    // and the eight after it are passed by.
    try std.testing.expectEqual(Stop.count, rig.cpu.run(2 * 10));
    try std.testing.expectEqual(fixed_trip.backoff - 8, waitAt(rig.cache, fixture.code));
    try std.testing.expectEqual(Stop.count, rig.cpu.run(2 * (@as(u64, fixed_trip.backoff) - 8)));
    try std.testing.expectEqual(@as(u16, 0), waitAt(rig.cache, fixture.code));
    // Out of waiting: the next trip is watched, misses, and the wait starts over.
    try std.testing.expectEqual(Stop.count, rig.cpu.run(2 * 2));
    try std.testing.expectEqual(fixed_trip.backoff - 1, waitAt(rig.cache, fixture.code));
}

const Fake = Fake_mod.Fake;

const QuietSource = chip_root.core.cpu.exception.quiet_source.QuietSource;

const BlockCache = chip_root.core.cpu.decode.block_cache.BlockCache;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_memmap = chip_root.core.memmap;

const bus_fault = chip_root.periph.fault.status.bus;

const status = chip_root.periph.fault.status;

const Stop = chip_root.core.cpu.cpu.Stop;

const fixed_trip = @This();

/// A core on the fixture RAM polling through a settled quiet source, with
/// formed blocks, as park_test.zig builds it.
const Rig = struct {
    ram: fixture.Ram = .{},
    fake: Fake = .{},
    quiet: QuietSource = undefined,
    cache: *BlockCache = undefined,
    cpu: test_Cpu = undefined,

    fn init(self: *Rig, code: []const u16) !void {
        for (code, 0..) |half, i| {
            self.ram.putHalf(fixture.code + @as(u32, @intCast(2 * i)), half);
        }
        self.cpu = try fixture.boot(&self.ram);
        self.quiet = .{ .inner = self.fake.source(), .memory = self.ram.view() };
        self.cache = try std.testing.allocator.create(BlockCache);
        self.cache.init();
        self.cpu.bus = self.quiet.bus();
        self.cpu.source = self.quiet.source();
        self.cpu.quiet = &self.quiet;
        self.cpu.blocks = self.cache;
        aim(&self.cpu);
    }

    fn deinit(self: *Rig) void {
        std.testing.allocator.destroy(self.cache);
    }
};

const flag: u32 = fixture.base + 0x200;

const copy: u32 = fixture.base + 0x204;

fn aim(cpu: *test_Cpu) void {
    cpu.regs.set(0, copy);
    cpu.regs.set(1, 0);
    cpu.regs.set(2, flag);
}

/// The same code stepped one instruction at a time, with no shortcut.
fn plain(ram: *fixture.Ram, code: []const u16, count: u64) !test_Cpu {
    for (code, 0..) |half, i| {
        ram.putHalf(fixture.code + @as(u32, @intCast(2 * i)), half);
    }
    var cpu = try fixture.boot(ram);
    aim(&cpu);
    try std.testing.expectEqual(Stop.count, cpu.run(count));
    return cpu;
}

// ThreadX's __tx_ts_wait, from arm-none-eabi-as 13.3:
// head: cpsid i; ldr r1, [r2]; str r1, [r0]; cbnz r1, ready; cpsie i;
// b head; ready: b ready.
const ts_wait = [_]u16{ 0xB672, 0x6811, 0x6001, 0xB909, 0xB662, 0xE7F9, 0xE7FE };

// adds r3, #1; b back.
const count_loop = [_]u16{ 0x3301, 0xE7FD };

// adds r3, #1; str r3, [r0]; b back.
const store_loop = [_]u16{ 0x3301, 0x6003, 0xE7FC };
