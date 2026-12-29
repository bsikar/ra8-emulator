//! The NPU model's path for a stream that is not the stand-in: read it from
//! QBASE, hand it to the Vela runner, and latch what happened in STATUS.
const builtin = @import("builtin");
const std = @import("std");

const Guest = @import("../../../core/cpu/memory/guest/guest.zig").Guest;
const npu = @import("../npu.zig");
const vela = @import("vela.zig");

const chip_root = @import("../../../root.zig");
const store_memory = @import("../../test_store_memory.zig");

/// Maximum command stream length read in one kick: 1 MiB (262,144 words).
pub const max_words: usize = 262_144;

/// What the Vela path did, kept apart from the stand-in's counters.
pub const Counters = struct {
    /// Programs that ran to their STOP.
    jobs: u32 = 0,
    /// Bytes those programs' DMA moved.
    moved: u64 = 0,
    /// Estimated Ethos-U55-256 compute + DMA cycles across completed jobs.
    cycles: u64 = 0,
    /// Block operators executed across completed jobs.
    ops: u64 = 0,
    /// MACs executed across completed jobs.
    macs: u64 = 0,
    /// NPU_OP_IRQ commands executed across completed jobs.
    irqs: u32 = 0,
    /// Programs stopped at an operator this model does not run yet.
    unmodelled: u32 = 0,
    /// Streams that do not walk to a STOP, or a QSIZE that cannot hold one.
    malformed: u32 = 0,
    /// Kicks where the stream or a DMA could not reach memory.
    refused: u32 = 0,

    /// Every kick this path took, whether it ran to STOP or faulted.
    pub fn kicks(self: Counters) u32 {
        return self.jobs +% self.faults();
    }

    /// The kicks that ended in a fault rather than a STOP.
    pub fn faults(self: Counters) u32 {
        return self.unmodelled +% self.malformed +% self.refused;
    }
};

fn reg64(unit: *const npu.Npu, low: u32) u64 {
    const lo = unit.reg[low / 4];
    const hi = unit.reg[(low + npu.geometry.hi_offset) / 4];
    return @as(u64, lo) | (@as(u64, hi) << 32);
}

/// BASEP0..7, the bus base of each region.
pub fn regions(unit: *const npu.Npu) vela.dma.Regions {
    var bases: vela.dma.Regions = undefined;
    for (&bases, 0..) |*base, index| {
        base.* = reg64(unit, npu.off.basep0 + @as(u32, @intCast(index)) * npu.geometry.basep_stride);
    }
    return bases;
}

fn fault(unit: *npu.Npu, bit: u32, counter: *u32) void {
    unit.state = bit | npu.field.status_irq;
    counter.* +%= 1;
    unit.npu_stall_cycles += 1;
    unit.due_irq = true;
}

const heap = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;
const stack_words: usize = 1024;
const stream_read_chunk: usize = 4096;

/// Read `into.len * 4` bytes at `base` in bulk chunks, or null if memory refused them.
fn readStream(memory: Guest, base: u32, into: []u32) ?void {
    const total_bytes = into.len * 4;
    if (comptime builtin.cpu.arch.endian() == .little) {
        const dst_bytes = std.mem.sliceAsBytes(into);
        var offset: usize = 0;
        while (offset < total_bytes) {
            const step = @min(total_bytes - offset, stream_read_chunk);
            memory.read(base + @as(u32, @intCast(offset)), dst_bytes[offset..][0..step]) catch return null;
            offset += step;
        }
        return;
    }
    var raw: [stream_read_chunk]u8 = undefined;
    var offset: usize = 0;
    while (offset < total_bytes) {
        const step = @min(total_bytes - offset, raw.len);
        memory.read(base + @as(u32, @intCast(offset)), raw[0..step]) catch return null;
        var i: usize = 0;
        while (i < step) : (i += 4) {
            into[(offset + i) / 4] = std.mem.readInt(u32, raw[i..][0..4], .little);
        }
        offset += step;
    }
}

fn executeStream(unit: *npu.Npu, memory: Guest, base: u32, words: []u32) void {
    const counters = &unit.vela;
    readStream(memory, base, words) orelse
        return fault(unit, npu.field.status_bus_error, &counters.refused);
    const bases = regions(unit);
    const cfg: vela.run.Config = .{ .macs_per_cycle = npu.macsPerCycle(unit.config) };
    const result = vela.run.runWithConfig(memory, &bases, words, cfg) catch |why| return switch (why) {
        error.OperatorNotModelled => fault(unit, npu.field.status_parse, &counters.unmodelled),
        error.Refused => fault(unit, npu.field.status_bus_error, &counters.refused),
        else => fault(unit, npu.field.status_parse, &counters.malformed),
    };
    unit.reg[npu.off.qread / 4] = @intCast(result.summary.words * 4);
    const mask = result.summary.stop_mask | result.irq_mask;
    const final_status = npu.field.status_cmd_end | npu.field.status_irq | (@as(u32, mask) << 16);
    counters.jobs +%= 1;
    counters.moved +%= result.moved;
    counters.cycles +%= result.cycles;
    counters.ops +%= result.ops;
    counters.macs +%= result.macs;
    counters.irqs +%= result.irq_count;
    unit.npu_active_cycles += result.active_cycles;
    unit.npu_stall_cycles += result.stall_cycles;
    unit.publishCompletion(final_status, result.cycles);
}

/// Run the stream at QBASE as a Vela program.
pub fn kick(unit: *npu.Npu, memory: Guest) void {
    const counters = &unit.vela;
    const base = reg64(unit, npu.off.qbase);
    const size = unit.reg[npu.off.qsize / 4];
    const count = size / 4;
    const max_end: u64 = @as(u64, std.math.maxInt(u32)) + 1;
    if (count == 0 or count > max_words or base > std.math.maxInt(u32) or size > max_end - base) {
        return fault(unit, npu.field.status_parse, &counters.malformed);
    }
    if (count <= stack_words) {
        var stack_buf: [stack_words]u32 = undefined;
        return executeStream(unit, memory, @intCast(base), stack_buf[0..count]);
    }
    const words = heap.alloc(u32, count) catch
        return fault(unit, npu.field.status_parse, &counters.malformed);
    defer heap.free(words);
    executeStream(unit, memory, @intCast(base), words);
}

test "a Vela DMA program kicked through the registers moves its bytes" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    var bytes: [0x40]u8 = undefined;
    for (&bytes, 0..) |*b, i| {
        b.* = @truncate(i * 3 + 1);
    }
    try bench.core.write(region0 + 0x10, &bytes);

    try bench.submit(&dma_program);

    var landed: [0x40]u8 = undefined;
    try bench.core.read(region1 + 0x20, &landed);
    try std.testing.expectEqualSlices(u8, &bytes, &landed);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.jobs);
    try std.testing.expectEqual(@as(u64, 0x40), bench.unit.vela.moved);
    const status = peek(&bench.unit, test_npu.off.status);
    try std.testing.expect(status & test_npu.field.status_cmd_end != 0);
    try std.testing.expect(status & test_npu.field.status_irq != 0);
}

test "a program that needs an operator faults as a parse error" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    try bench.submit(&[_]u32{ 0x0000_0002, 0x0000_0000 });
    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.unmodelled);
    const status = peek(&bench.unit, test_npu.off.status);
    try std.testing.expect(status & test_npu.field.status_parse != 0);
    try std.testing.expect(status & test_npu.field.status_cmd_end == 0);
}

test "a stream with no STOP is malformed" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    try bench.submit(&[_]u32{ 0x0000_0011, 0x0000_0012 });
    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.malformed);
}

test "a DMA into unmapped memory is a bus error" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    var program = dma_program;
    program[5] = 0x0010_0000; // DMA0_DST far past the mapped arena
    try bench.submit(&program);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.refused);
    try std.testing.expect(peek(&bench.unit, test_npu.off.status) & test_npu.field.status_bus_error != 0);
}

test "the regions come from BASEP0..7" {
    var unit = test_npu.Npu.init();
    poke(&unit, test_npu.off.basep0 + 3 * test_npu.geometry.basep_stride, 0x2200_0000);
    try std.testing.expectEqual(@as(u64, 0x2200_0000), chip_self.regions(&unit)[3]);
}

test "the report counts a Vela kick whether it reached STOP or faulted" {
    const t_Counters = @TypeOf(test_npu.Npu.init().vela);
    try std.testing.expectEqual(@as(u32, 0), (t_Counters{}).kicks());
    const ran: t_Counters = .{ .jobs = 1, .moved = 64 };
    try std.testing.expectEqual(@as(u32, 1), ran.kicks());
    try std.testing.expectEqual(@as(u32, 0), ran.faults());
    const refused: t_Counters = .{ .unmodelled = 1, .malformed = 2, .refused = 4 };
    try std.testing.expectEqual(@as(u32, 7), refused.faults());
    try std.testing.expectEqual(@as(u32, 7), refused.kicks());
}

const chip_self = @This();

const test_npu = chip_root.periph.npu;

const test_Guest = store_memory.Guest;

const arena_base: u32 = chip_root.core.memmap.dtcm_end - arena_size;

const arena_size: u32 = 0x4000;

const stream_at: u32 = arena_base;

const region0: u32 = arena_base + 0x1000;

const region1: u32 = arena_base + 0x2000;

fn poke(unit: *test_npu.Npu, offset: u32, value: u32) void {
    unit.write(test_npu.win_base + offset, 4, value);
}

fn peek(unit: *test_npu.Npu, offset: u32) u32 {
    return unit.read(test_npu.win_base + offset, 4);
}

const Bench = struct {
    core: test_Guest,
    unit: test_npu.Npu,

    fn open(self: *Bench) !void {
        self.core = try store_memory.open();
        self.unit = test_npu.Npu.init();
        self.unit.memory = self.core;
    }

    fn close(self: *Bench) void {
        store_memory.close(self.core);
    }

    fn submit(self: *Bench, words: []const u32) !void {
        for (words, 0..) |word, index| {
            try self.core.writeWord(stream_at + @as(u32, @intCast(index)) * 4, word);
        }
        poke(&self.unit, test_npu.off.qbase, stream_at);
        poke(&self.unit, test_npu.off.qsize, @intCast(words.len * 4));
        poke(&self.unit, test_npu.off.basep0, region0);
        poke(&self.unit, test_npu.off.basep0 + test_npu.geometry.basep_stride, region1);
        poke(&self.unit, test_npu.off.command, test_npu.field.cmd_run);
    }
};

/// Region 0 offset 0x10 to region 1 offset 0x20, 0x40 bytes, then STOP.
const dma_program = [_]u32{
    0x0000_0130, 0x0001_0131,
    0x0000_4030, 0x0000_0010,
    0x0000_4031, 0x0000_0020,
    0x0000_4032, 0x0000_0040,
    0x0000_0010, 0x0000_0011,
    0x0000_0000,
};

test "QBASE near u64 max faults cleanly as malformed instead of overflowing" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var unit = chip_root.periph.npu.Npu.init();
    unit.memory = core;
    unit.write(chip_root.periph.npu.win_base + chip_root.periph.npu.off.qbase, 4, 0xFFFF_FFFC);
    unit.write(chip_root.periph.npu.win_base + chip_root.periph.npu.off.qbase + 4, 4, 0xFFFF_FFFF);
    unit.write(chip_root.periph.npu.win_base + chip_root.periph.npu.off.qsize, 4, 16);
    kick(&unit, core);
    try std.testing.expectEqual(@as(u32, 1), unit.vela.malformed);
    try std.testing.expect(unit.state & chip_root.periph.npu.field.status_parse != 0);
}

test "a stream larger than stack_words executes via heap fallback identically" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    var big_prog: [1100]u32 = @splat(0x0000_0011);
    for (dma_program, 0..) |w, i| {
        big_prog[i] = w;
    }
    big_prog[dma_program.len - 1] = 0x0000_0011;
    big_prog[big_prog.len - 1] = 0x0000_0000;
    var bytes: [0x40]u8 = undefined;
    for (&bytes, 0..) |*b, i| {
        b.* = @truncate(i *% 5 +% 9);
    }
    try bench.core.write(region0 + 0x10, &bytes);
    const big_at: u32 = chip_root.core.memmap.sram_base;
    for (big_prog, 0..) |word, index| {
        try bench.core.writeWord(big_at + @as(u32, @intCast(index)) * 4, word);
    }
    poke(&bench.unit, test_npu.off.qbase, big_at);
    poke(&bench.unit, test_npu.off.qsize, @intCast(big_prog.len * 4));
    poke(&bench.unit, test_npu.off.basep0, region0);
    poke(&bench.unit, test_npu.off.basep0 + test_npu.geometry.basep_stride, region1);
    poke(&bench.unit, test_npu.off.command, test_npu.field.cmd_run);

    var landed: [0x40]u8 = undefined;
    try bench.core.read(region1 + 0x20, &landed);
    try std.testing.expectEqualSlices(u8, &bytes, &landed);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.jobs);
    try std.testing.expectEqual(@as(u64, 0x40), bench.unit.vela.moved);
}

test "Vela NPU_OP_IRQ latches its 16-bit mask into NPU_STATUS and counts irqs" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    try bench.submit(&[_]u32{ (0x005A << 16) | 0x0001, 0x0000_0000 });
    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.irqs);
    const status = peek(&bench.unit, test_npu.off.status);
    try std.testing.expectEqual(@as(u32, 0x005A_0022), status);
}
