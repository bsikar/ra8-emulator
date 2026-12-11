//! The NPU model's path for a stream that is not the stand-in: read it from
//! QBASE, hand it to the Vela runner, and latch what happened in STATUS.
const std = @import("std");

const Guest = @import("../../../core/cpu/memory/guest/guest.zig").Guest;
const npu = @import("../npu.zig");
const vela = @import("vela.zig");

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
    /// Programs stopped at an operator this model does not run yet.
    unmodelled: u32 = 0,
    /// Streams that do not walk to a STOP, or a QSIZE that cannot hold one.
    malformed: u32 = 0,
    /// Kicks where the stream or a DMA could not reach memory.
    refused: u32 = 0,

    /// Every kick this path took, whether it ran to STOP or faulted.
    pub fn kicks(self: Counters) u32 {
        return self.jobs + self.faults();
    }

    /// The kicks that ended in a fault rather than a STOP.
    pub fn faults(self: Counters) u32 {
        return self.unmodelled + self.malformed + self.refused;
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
    unit.due_irq = true;
}

/// Read `into.len * 4` bytes at `base` in chunks, or null if memory refused them.
fn readStream(memory: Guest, base: u32, into: []u32) ?void {
    var raw: [vela.dma.chunk]u8 = undefined;
    const total_bytes = into.len * 4;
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

/// Run the stream at QBASE as a Vela program.
pub fn kick(unit: *npu.Npu, memory: Guest) void {
    const counters = &unit.vela;
    const base = reg64(unit, npu.off.qbase);
    const size = unit.reg[npu.off.qsize / 4];
    const count = size / 4;
    if (count == 0 or count > max_words or base + size > std.math.maxInt(u32)) {
        return fault(unit, npu.field.status_parse, &counters.malformed);
    }
    const words = std.heap.page_allocator.alloc(u32, count) catch
        return fault(unit, npu.field.status_parse, &counters.malformed);
    defer std.heap.page_allocator.free(words);
    readStream(memory, @intCast(base), words) orelse
        return fault(unit, npu.field.status_bus_error, &counters.refused);
    const bases = regions(unit);
    const result = vela.run.run(memory, &bases, words) catch |why| return switch (why) {
        error.OperatorNotModelled => fault(unit, npu.field.status_parse, &counters.unmodelled),
        error.Refused => fault(unit, npu.field.status_bus_error, &counters.refused),
        else => fault(unit, npu.field.status_parse, &counters.malformed),
    };
    unit.reg[npu.off.qread / 4] = @intCast(result.summary.words * 4);
    unit.state = npu.field.status_cmd_end | npu.field.status_irq |
        (@as(u32, result.summary.stop_mask) << 16);
    counters.jobs +%= 1;
    counters.moved +%= result.moved;
    counters.cycles +%= result.cycles;
    counters.ops +%= result.ops;
    counters.macs +%= result.macs;
    unit.due_irq = true;
}
