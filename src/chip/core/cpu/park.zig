//! A park loop retires at once (RA8EMU-450).
//!
//! Firmware that has nothing left to do often spins in `b .` or a run of
//! NOPs ending in a branch back to the first of them. Such a loop reads and
//! writes nothing, so once the interrupt poll has settled on "nothing to
//! take", no trip round it can change what is pending before the stretch
//! ends: the board only moves at stretch boundaries (quiet_source.zig). `run`
//! then retires every whole trip that fits in what is left of the stretch in
//! one go, leaving the PC where those trips would have left it.
//!
//! It stays off whenever anyone watches single instructions (a retire
//! listener, the lockstep wrapper, which runs without a quiet source) and
//! for any block that is not tracked, so rewritten code never counts.
const std = @import("std");

const block = @import("block/block.zig");
const block_cache = @import("block/cache.zig");
const Cpu = @import("cpu.zig").Cpu;
const it_state = @import("it_state.zig");
const regs_mod = @import("regs.zig");

const chip_root = @import("../../root.zig");
const Fake_mod = @import("exception/test_fake_source.zig");
const fixture = @import("exception/test_ram.zig");

/// The narrow NOP hint.
const nop: u16 = 0xBF00;

/// How many instructions `run` may retire at once from the PC: a whole
/// number of trips round a park loop, no more than `left`. 0 when the PC is
/// not on one or the core cannot be sure nothing changes meanwhile.
pub fn skippable(cpu: *const Cpu, left: u64) u64 {
    const found = calmHead(cpu) orelse return 0;
    const trip = tripLength(found) orelse return 0;
    if (left < trip) return 0;
    return left - left % trip;
}

/// Instructions `run` may retire at once from the PC: whole trips round a
/// park loop, else round a loop whose trip changes nothing (RA8EMU-463).
/// A park or fixed trip skip notes the core parked on its trip watch, so a
/// boundary can tell a parked core from a busy one (RA8EMU-1120).
pub fn trips(cpu: *Cpu, left: u64) u64 {
    const n = skippable(cpu, left);
    if (n == 0) return cpu.trip.observe(cpu, left);
    cpu.trip.parked = true;
    return n;
}

/// The tracked block starting at the PC, when nothing watches single
/// instructions and the poll has settled, so no trip round a loop there can
/// change what is pending before the stretch ends. Shared with
/// fixed_trip.zig (RA8EMU-463).
pub fn calmHead(cpu: *const Cpu) ?*block.Block {
    if (cpu.retire_listener != null or cpu.waiting != null) return null;
    const quiet = cpu.quiet orelse return null;
    if (!quiet.settled and !(quiet.hushed and quiet.clear)) return null;
    const cache = cpu.blocks orelse return null;
    if (cache.lines.dirty) return null;
    const xpsr = cpu.regs.xpsr;
    if (xpsr & regs_mod.xpsr_bits.thumb == 0 or xpsr & regs_mod.xpsr_bits.bti != 0) return null;
    if (it_state.active(it_state.get(xpsr))) return null;
    const pc = cpu.regs.pc;
    const found = &cache.blocks[(pc >> 1) & (block_cache.slots - 1)];
    if (found.len == 0 or found.start != pc or !found.tracked) return null;
    return found;
}

/// Instructions in one trip round `formed` when it is a park loop: narrow
/// NOPs, then a narrow unconditional B back to its first instruction.
pub fn tripLength(formed: *const block.Block) ?u64 {
    const all = formed.items();
    if (all.len == 0) return null;
    for (all[0 .. all.len - 1]) |one| {
        if (one.instr.size != 2 or one.instr.hw1 != nop) return null;
    }
    const last = all[all.len - 1].instr;
    if (last.size != 2 or last.hw1 & 0xF800 != 0xE000) return null;
    const offset: i32 = @as(i32, @as(i11, @bitCast(@as(u11, @truncate(last.hw1))))) * 2;
    const target = last.address +% 4 +% @as(u32, @bitCast(offset));
    return if (target == formed.start) all.len else null;
}

const chip_self = @This();

const Fake = Fake_mod.Fake;

const QuietSource = chip_root.core.cpu.exception.quiet_source.QuietSource;

const BlockCache = chip_root.core.cpu.decode.block_cache.BlockCache;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const RetireListener = chip_root.core.cpu.cpu.RetireListener;

/// A core on the fixture RAM polling through a settled quiet source, with
/// formed blocks.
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
    }

    fn deinit(self: *Rig) void {
        std.testing.allocator.destroy(self.cache);
    }
};

/// The same code stepped one instruction at a time, with no shortcut.
fn plain(code: []const u16, count: u64) !test_Cpu {
    var ram: fixture.Ram = .{};
    for (code, 0..) |half, i| {
        ram.putHalf(fixture.code + @as(u32, @intCast(2 * i)), half);
    }
    var cpu = try fixture.boot(&ram);
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, cpu.run(count));
    return cpu;
}

// NOP; B back to the NOP.
const park_loop = [_]u16{ 0xBF00, 0xE7FD };

// STR r0, [r1]; B back to the STR.
const store_loop = [_]u16{ 0x6008, 0xE7FD };

test "a park loop retires whole trips at once and ends where stepping would" {
    var rig: Rig = .{};
    try rig.init(&park_loop);
    defer rig.deinit();
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, rig.cpu.run(1001));
    const stepped = try plain(&park_loop, 1001);
    try std.testing.expectEqual(stepped.retired, rig.cpu.retired);
    try std.testing.expectEqual(stepped.regs.pc, rig.cpu.regs.pc);
    // Stepped, the loop would start its block about 500 times.
    try std.testing.expect(rig.cache.reused < 8);
}

test "a b-to-itself loop is a park loop of one" {
    var rig: Rig = .{};
    try rig.init(&.{0xE7FE});
    defer rig.deinit();
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, rig.cpu.run(777));
    try std.testing.expectEqual(@as(u64, 777), rig.cpu.retired);
    try std.testing.expectEqual(fixture.code, rig.cpu.regs.pc);
    try std.testing.expect(rig.cache.reused < 8);
}

test "a loop that stores is not a park loop" {
    var rig: Rig = .{};
    try rig.init(&store_loop);
    defer rig.deinit();
    rig.cpu.regs.set(1, fixture.base + 0x200);
    const found = chip_self.calmHead(&rig.cpu);
    try std.testing.expect(found == null or chip_self.tripLength(found.?) == null);
    // RA8EMU-463 may still retire it once a trip stores the value already
    // there; the count and the PC come out as stepping leaves them.
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, rig.cpu.run(1000));
    try std.testing.expectEqual(@as(u64, 1000), rig.cpu.retired);
    try std.testing.expectEqual(fixture.code, rig.cpu.regs.pc);
}

const Counter = struct {
    seen: u64 = 0,
    fn listener(self: *Counter) RetireListener {
        return .{ .context = self, .instructionFn = hear };
    }
    fn hear(context: *anyopaque, _: u32) void {
        const self: *Counter = @ptrCast(@alignCast(context));
        self.seen += 1;
    }
};

test "a retire listener hears every trip" {
    var rig: Rig = .{};
    try rig.init(&park_loop);
    defer rig.deinit();
    var counter: Counter = .{};
    rig.cpu.retire_listener = counter.listener();
    try std.testing.expectEqual(chip_root.core.cpu.cpu.Stop.count, rig.cpu.run(1000));
    try std.testing.expectEqual(@as(u64, 1000), counter.seen);
}

test "a pending interrupt is never skipped past" {
    var rig: Rig = .{};
    try rig.init(&park_loop);
    defer rig.deinit();
    _ = rig.cpu.run(10);
    rig.fake.pending = .{ .number = 11, .priority = 0 };
    rig.quiet.stir();
    _ = rig.cpu.run(100);
    try std.testing.expectEqual(@as(u32, 1), rig.fake.taken);
}

test "a park loop's skip notes the core parked (RA8EMU-1120)" {
    var rig: Rig = .{};
    try rig.init(&park_loop);
    defer rig.deinit();
    _ = rig.cpu.run(1001);
    try std.testing.expect(rig.cpu.trip.parked);
}

test "a run that retires no whole trips clears the park note" {
    var rig: Rig = .{};
    try rig.init(&park_loop);
    defer rig.deinit();
    _ = rig.cpu.run(1001);
    var counter: Counter = .{};
    rig.cpu.retire_listener = counter.listener();
    _ = rig.cpu.run(10);
    try std.testing.expect(!rig.cpu.trip.parked);
}

test "a taken exception clears the park note" {
    var rig: Rig = .{};
    try rig.init(&park_loop);
    defer rig.deinit();
    _ = rig.cpu.run(1001);
    rig.cpu.trip.reclaim(&rig.cpu, false, true);
    try std.testing.expect(!rig.cpu.trip.parked);
}
