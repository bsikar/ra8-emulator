//! DMAC0: the direct memory access controller, which copies a buffer on one
//! register store instead of a loop of loads and stores.
//!
//! Eight channels at 0x4000_A000, 0x40 apart. The shared module bank next
//! door, whose DMAST.DMST is the activation gate over all eight, is its own
//! file (dma_bank.zig) and this block asks it before every request. A channel is programmed with DMSAR, DMDAR, DMCRA,
//! DMCRB, DMTMD
//! and DMAMD, armed with DMCNT.DTE, and triggered with a DMREQ.SWREQ store.
//! Unlike the DTC next door, nothing about the transfer lives in memory: the
//! registers ARE the descriptor, which is why there is no vector table here.
//!
//! Key model invariants enforced below: DMREQ.CLRS governs single-shot vs
//! whole-count activation, DMAST gates transfers, DMCNT.DTE clears when the
//! count is spent, and increment/decrement/fixed address modes are all
//! distinguished.
//!
//! ONE DIVERGENCE OF THIS TREE'S OWN, SAID OUT LOUD: the copy happens inside
//! the SWREQ store, as it does on dev, but the transfer-end interrupt does
//! not: it is queued and raised at the chunk boundary with the rest of the
//! events, so firmware sees the bytes immediately and the interrupt one
//! boundary later.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

const ChipEventTable = @import("../elc/chip_events.zig").ChipEventTable;
const dma_bank = @import("../dma_bank.zig");
const dma_copy = @import("../dma_copy.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

pub const regs = @import("regs.zig");
pub const xfer = @import("xfer.zig");

/// DMAC0 channel geometry (ra8_hal/regs/dmac.zig).
pub const win_base: u32 = 0x4000_A000;
pub const channel_stride: u32 = 0x40;
pub const channel_count: usize = 8;
pub const win_span: u32 = channel_stride * @as(u32, channel_count);

/// DMAC0 channel-0 transfer-end event; the eight channels run from there.
const event_base: u16 = 0x0E0;

/// The register map of one channel, and the lanes each register occupies,
/// live in src/chip/periph/dmac/regs.zig. They are re-exported here because a
/// channel's window is what most callers mean by "the DMAC".
pub const off = regs.off;
pub const field = regs.field;

/// A ceiling on one continuous request, so a mis-programmed channel stops
/// instead of walking the whole address space.
const max_units: u32 = 0x1_0000;

/// Why a request moved nothing. Every one of these reads back to the firmware
/// as a channel that simply did not transfer, so they are counted and
/// reported rather than passed over.
pub const Refusal = union(enum) {
    /// DMAST.DMST is clear: the module was never started, so no channel
    /// transfers. dev shadows DMAST and copies anyway.
    stopped,
    /// DMCNT.DTE is clear, which is also what a finished channel looks like.
    disarmed,
    /// The count is spent and the channel was not re-armed.
    spent,
    /// No engine behind the board, which only a test builds.
    unbacked,
    /// A channel shape this model will not invent a transfer for.
    unsupported: xfer.Unsupported,
};

pub fn refusalName(reason: Refusal) []const u8 {
    return switch (reason) {
        .unsupported => |detail| @tagName(detail),
        else => @tagName(reason),
    };
}

pub const Due = Bounded(u16, channel_count);

pub const Metrics = struct {
    dma_transfers: u64 = 0,
    dma_stall_cycles: u64 = 0,
    bus_contention_cycles: u64 = 0,
};

/// A channel's two running counts, taken together so they can be put back as
/// they stood.
const Counts = struct {
    /// Units left in the current block.
    pending: u32,
    /// Blocks left.
    blocks: u32,
};

/// One channel: its registers, the counts it latched when it was armed, and
/// what it has moved.
pub const Channel = struct {
    dmsar: u32 = 0,
    dmdar: u32 = 0,
    dmcra: u32 = 0,
    dmcrb: u32 = 0,
    dmofr: u32 = 0,
    dmtmd: u16 = 0,
    dmamd: u16 = 0,
    dmint: u8 = 0,
    dmcnt: u8 = 0,
    dmsts: u8 = 0,
    /// Units left in the current block, latched from DMCRAL when DTE went up.
    pending: u32 = 0,
    /// Blocks left, latched from DMCRB.
    blocks: u32 = 0,
    requests: u32 = 0,
    units: u64 = 0,
    bytes: u64 = 0,
    completions: u32 = 0,
    /// Requests a memory fault cut short before the last of their units.
    faults: u32 = 0,

    pub fn armed(self: *const Channel) bool {
        return self.dmcnt & field.dte != 0;
    }

    pub fn plan(self: *const Channel) xfer.Plan {
        return xfer.Plan.decode(self.dmtmd, self.dmamd);
    }

    pub fn quiet(self: *const Channel) bool {
        return self.requests == 0 and !self.armed();
    }

    /// DMCNT.DTE going up loads the counts, the way silicon does: a channel
    /// whose count is spent has to be re-armed before it moves again.
    pub fn arm(self: *Channel) void {
        self.pending = xfer.latchedCount(self.dmcra);
        self.blocks = xfer.latchedBlocks(self.dmcrb);
    }

    /// The counts as they stand, so a request memory cuts short can put back
    /// what it was going to pay for and never moved.
    pub fn latched(self: *const Channel) Counts {
        return .{ .pending = self.pending, .blocks = self.blocks };
    }

    fn relatch(self: *Channel, saved: Counts) void {
        self.pending = saved.pending;
        self.blocks = saved.blocks;
    }

    /// Spend one request's worth of counts and answer the units it is worth.
    fn spend(self: *Channel, shape: xfer.Plan) u32 {
        if (shape.mode != .block) {
            self.pending -= 1;
            return 1;
        }
        const size = @min(xfer.blockSize(self.dmcra), max_units);
        self.blocks -= 1;
        if (self.blocks == 0) self.pending = 0;
        return size;
    }

    fn done(self: *const Channel, shape: xfer.Plan) bool {
        return if (shape.mode == .block) self.blocks == 0 else self.pending == 0;
    }
};

/// The eight channels, the module gate over them, and the counters behind the
/// end-of-run line.
pub const Dmac = struct {
    channels: [channel_count]Channel = @splat(.{}),
    /// The machine whose memory a transfer moves. wiring.attachBlocks points
    /// this at the run's guest memory; a board built without one declines
    /// every request.
    memory: ?Guest = null,
    /// The module bank next door, whose DMAST.DMST gates every channel.
    /// wiring.attachBlocks points this at the board's own bank, not a copy.
    bank: *const dma_bank.Bank,
    due: Due = Due{},
    refused: u32 = 0,
    dropped_events: u32 = 0,
    last_refusal: ?Refusal = null,
    dma_transfers: u64 = 0,
    dma_stall_cycles: u64 = 0,
    bus_contention_cycles: u64 = 0,
    event_base: u16 = event_base,

    pub fn init(bank: *const dma_bank.Bank) Dmac {
        return .{ .bank = bank };
    }

    pub fn setEvents(self: *Dmac, table: ChipEventTable) void {
        self.event_base = table.dmac0_int;
    }

    pub fn started(self: *const Dmac) bool {
        return self.bank.started();
    }

    pub fn metrics(self: *const Dmac) Metrics {
        return .{
            .dma_transfers = self.dma_transfers,
            .dma_stall_cycles = self.dma_stall_cycles,
            .bus_contention_cycles = self.bus_contention_cycles,
        };
    }

    pub fn quiet(self: *const Dmac) bool {
        if (self.refused != 0 or self.started()) return false;
        for (&self.channels) |*channel| {
            if (!channel.quiet()) return false;
        }
        return true;
    }

    /// The transfer-end interrupts this boundary, drained by the board.
    pub fn dueEvents(self: *Dmac) Due {
        const ready = self.due;
        self.due = Due{};
        return ready;
    }

    /// One software transfer request on a channel. With DMREQ.CLRS clear the
    /// request is worth ONE transfer and clears itself, which is the line dev
    /// gets wrong; with CLRS set it stays asserted and the count drains.
    pub fn request(self: *Dmac, index: usize, continuous: bool) void {
        const shape = self.channels[index].plan();
        if (!self.started()) return self.refuse(.stopped);
        if (!self.channels[index].armed()) return self.refuse(.disarmed);
        if (shape.unsupported()) |reason| return self.refuse(.{ .unsupported = reason });
        if (self.channels[index].pending == 0) return self.refuse(.spent);
        if (self.memory == null) return self.refuse(.unbacked);
        self.channels[index].dmsts |= field.act;
        while (true) {
            // A continuous request drains the count, but not over an address
            // memory has just refused: that walks the rest of the count into
            // the same wall one unit at a time.
            if (self.transfer(index, shape)) break;
            if (!continuous or self.channels[index].done(shape)) break;
        }
        self.settle(index, shape);
    }

    /// One request's worth of units, with the addresses and the running count
    /// left where they now stand so a polling driver sees progress. Answers
    /// whether memory cut the request short of the units it asked for.
    ///
    /// A SHORT REQUEST PAYS FOR NOTHING. The units that reached the
    /// destination stay there and the addresses stand over them, but the
    /// counts go back as they were, because this request did not deliver what
    /// they were spent on. That is also what keeps the channel from claiming
    /// it finished: settle() only takes DTE down and raises DTIF once the
    /// counts are done, and counts that were put back are not. Same rule
    /// dtc.zig takes for a block that ran off the end of memory.
    fn transfer(self: *Dmac, index: usize, shape: xfer.Plan) bool {
        const channel = &self.channels[index];
        const saved = channel.latched();
        const start_src = channel.dmsar;
        const start_dst = channel.dmdar;
        const units = @min(channel.spend(shape), max_units);
        const moved = self.copy(channel, shape, units);
        channel.requests +%= 1;
        channel.units += moved;
        channel.bytes += moved * shape.unit();
        const short = moved != units;
        var other_armed: u32 = 0;
        for (&self.channels, 0..) |*ch, idx| {
            if (idx != index and ch.armed()) other_armed += 1;
        }
        const cost = xfer.transferCost(start_src, start_dst, moved, other_armed, short);
        self.dma_transfers += cost.dma_transfers;
        self.dma_stall_cycles += cost.dma_stall_cycles;
        self.bus_contention_cycles += cost.bus_contention_cycles;
        if (short) {
            channel.faults +%= 1;
            channel.relatch(saved);
        }
        channel.dmcra = xfer.withCount(channel.dmcra, channel.pending);
        channel.dmcrb = channel.blocks;
        return short;
    }

    /// Move `units` units, walking each address by what its mode says. A unit
    /// memory refuses stops the transfer where it stands rather than skipping
    /// on, so the addresses left behind are the ones that faulted.
    fn copy(self: *Dmac, channel: *Channel, shape: xfer.Plan, units: u32) u32 {
        const memory = self.memory.?;
        const width = shape.unit();
        if (shape.source == .increment and shape.destination == .increment and units > 1) {
            return dma_copy.copyIncrementing(memory, &channel.dmsar, &channel.dmdar, width, units);
        }
        const source_step = shape.step(shape.source);
        const dest_step = shape.step(shape.destination);
        var cell: [4]u8 = undefined;
        var moved: u32 = 0;
        while (moved < units) : (moved += 1) {
            const slice = cell[0..width];
            memory.read(channel.dmsar, slice) catch return moved;
            memory.write(channel.dmdar, slice) catch return moved;
            channel.dmsar = xfer.walk(channel.dmsar, source_step);
            channel.dmdar = xfer.walk(channel.dmdar, dest_step);
        }
        return moved;
    }

    /// The transfer is synchronous here, so ACT is down again by the time the
    /// store returns. A spent count takes DTE down with it (dev leaves it up,
    /// and its zero count then reads as a full 1024 units on the next
    /// request) and queues the transfer-end interrupt if DMINT.DTIE is set.
    fn settle(self: *Dmac, index: usize, shape: xfer.Plan) void {
        const channel = &self.channels[index];
        channel.dmsts &= ~field.act;
        if (!channel.done(shape)) return;
        channel.dmcnt &= ~field.dte;
        channel.dmsts |= field.dtif;
        channel.completions +%= 1;
        if (channel.dmint & field.dtie == 0) return;
        self.due.append(self.event_base + @as(u16, @intCast(index))) catch {
            self.dropped_events +%= 1;
        };
    }

    fn refuse(self: *Dmac, reason: Refusal) void {
        self.last_refusal = reason;
        self.refused +%= 1;
    }

    pub fn read(self: *Dmac, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const index = offset / channel_stride;
        if (index >= channel_count) return 0;
        const local = offset % channel_stride;
        const value = regs.wordValue(&self.channels[index], lanes.word(local));
        return lanes.part(value, lanes.lane(local), width);
    }

    pub fn write(self: *Dmac, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        const index = offset / channel_stride;
        if (index >= channel_count) return;
        const local = offset % channel_stride;
        const base = lanes.word(local);
        const at = lanes.lane(local);
        const channel = &self.channels[index];
        const merged = lanes.merge(regs.wordValue(channel, base), at, width, value);
        const asked = regs.apply(channel, base, merged, lanes.named(at, width));
        if (asked) |ask| self.request(index, ask.continuous);
    }

    pub fn block(self: *Dmac) periph.Block {
        return .{
            .name = "DMAC channels",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Dmac = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Dmac = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// Recover the owning Dmac from a peripheral registry block if it matches.
pub fn fromBlock(blk: periph.Block) ?*const Dmac {
    if (blk.readFn != readThunk) return null;
    return @ptrCast(@alignCast(blk.context));
}

/// The base address of one channel's registers.
pub fn channelAddress(index: usize) u32 {
    return win_base + channel_stride * @as(u32, @intCast(index));
}

test "a request with the module never started moves nothing" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = test_dma_bank.Bank.init();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 4);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(u8, 0), try byteAt(core, dest_at));
    try std.testing.expectEqual(dmac.Refusal.stopped, unit.last_refusal.?);
}

test "a request on a channel that was never armed moves nothing" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    unit.write(test_at(dmac.off.dmsar), 4, source_at);
    unit.write(test_at(dmac.off.dmdar), 4, dest_at);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(dmac.Refusal.disarmed, unit.last_refusal.?);
}

test "one request moves ONE unit with CLRS clear, not the whole count" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 4);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(u8, 0xA0), try byteAt(core, dest_at));
    try std.testing.expectEqual(@as(u8, 0), try byteAt(core, dest_at + 1));
    try std.testing.expectEqual(@as(u64, 1), unit.channels[test_channel].units);
    try std.testing.expectEqual(@as(u32, 3), unit.read(test_at(dmac.off.dmcra), 4));
}

test "the addresses are left where the unit stopped, so requests carry on" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 4);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(u8, 0xA1), try byteAt(core, dest_at + 1));
    try std.testing.expectEqual(source_at + 2, unit.read(test_at(dmac.off.dmsar), 4));
    try std.testing.expectEqual(dest_at + 2, unit.read(test_at(dmac.off.dmdar), 4));
}

test "CLRS keeps the request asserted, so one store drains the count" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 4);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    for (0..4) |index| {
        try std.testing.expectEqual(
            @as(u8, @intCast(0xA0 + index)),
            try byteAt(core, dest_at + @as(u32, @intCast(index))),
        );
    }
    try std.testing.expectEqual(@as(u64, 4), unit.channels[test_channel].units);
}

test "the count spent takes DMCNT.DTE down and latches DMSTS.DTIF" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 2);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(dmac.off.dmcnt), 1));
    try std.testing.expectEqual(@as(u32, dmac.field.dtif), unit.read(test_at(dmac.off.dmsts), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[test_channel].completions);
}

test "a further request on a spent channel copies nothing, which dev gets wrong" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 2);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    const moved = unit.channels[test_channel].units;
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    try std.testing.expectEqual(moved, unit.channels[test_channel].units);
    try std.testing.expectEqual(dmac.Refusal.disarmed, unit.last_refusal.?);
}

test "re-arming the channel reloads the counts" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 2);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    unit.write(test_at(dmac.off.dmcra), 4, 2);
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
    try std.testing.expectEqual(@as(u32, 2), unit.channels[test_channel].pending);
}

test "block mode moves one block per request, not the whole buffer" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    // Block mode and the block count have to be in before DMCNT.DTE goes
    // up: arming is what latches them, the same order silicon needs.
    programCopy(&unit, 4 << xfer.count.high_shift | 4);
    unit.write(test_at(dmac.off.dmcnt), 1, 0);
    unit.write(test_at(dmac.off.dmcrb), 4, 2);
    unit.write(test_at(dmac.off.dmtmd), 2, 2 << xfer.field.md_shift);
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(u64, 4), unit.channels[test_channel].units);
    try std.testing.expectEqual(@as(u8, 0xA3), try byteAt(core, dest_at + 3));
    try std.testing.expectEqual(@as(u8, 0), try byteAt(core, dest_at + 4));
    try std.testing.expectEqual(@as(u32, 1), unit.read(test_at(dmac.off.dmcrb), 4));
}

test "a decrementing source walks backwards, which dev treats as fixed" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 2);
    unit.write(test_at(dmac.off.dmsar), 4, source_at + 3);
    unit.write(test_at(dmac.off.dmamd), 2, 3 << xfer.field.sm_shift | 2 << xfer.field.dm_shift);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    try std.testing.expectEqual(@as(u8, 0xA3), try byteAt(core, dest_at));
    try std.testing.expectEqual(@as(u8, 0xA2), try byteAt(core, dest_at + 1));
}

test "a fixed destination is written over and over, the way a FIFO is fed" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 3);
    unit.write(test_at(dmac.off.dmamd), 2, 2 << xfer.field.sm_shift);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    try std.testing.expectEqual(@as(u8, 0xA2), try byteAt(core, dest_at));
    try std.testing.expectEqual(@as(u8, 0), try byteAt(core, dest_at + 1));
}

test "word units move four bytes at a time" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 2);
    unit.write(test_at(dmac.off.dmtmd), 2, 2 << xfer.field.sz_shift);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(u8, 0xA3), try byteAt(core, dest_at + 3));
    try std.testing.expectEqual(@as(u8, 0), try byteAt(core, dest_at + 4));
    try std.testing.expectEqual(@as(u64, 4), unit.channels[test_channel].bytes);
}

test "a repeat-mode channel is declined instead of approximated" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 4);
    unit.write(test_at(dmac.off.dmtmd), 2, 1 << xfer.field.md_shift);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(u8, 0), try byteAt(core, dest_at));
    try std.testing.expectEqual(
        xfer.Unsupported.repeat_mode,
        unit.last_refusal.?.unsupported,
    );
}

test "the transfer-end event is queued only when DMINT.DTIE is set" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 1);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);

    unit.write(test_at(dmac.off.dmcra), 4, 1);
    unit.write(test_at(dmac.off.dmint), 1, dmac.field.dtie);
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(dmac.event_base, due.get(0));
}

test "DMSTS is write-0-to-clear, the same polarity the ICU uses" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 1);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(@as(u32, dmac.field.dtif), unit.read(test_at(dmac.off.dmsts), 1));
    unit.write(test_at(dmac.off.dmsts), 1, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(dmac.off.dmsts), 1));
}

test "a board with no memory behind it declines the request" {
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    programCopy(&unit, 4);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
    try std.testing.expectEqual(dmac.Refusal.unbacked, unit.last_refusal.?);
}

test "each channel has its own window" {
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.write(dmac.channelAddress(3) + dmac.off.dmsar, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.channels[3].dmsar);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].dmsar);
    try std.testing.expectEqual(
        @as(u32, 0x1234_5678),
        unit.read(dmac.channelAddress(3) + dmac.off.dmsar, 4),
    );
}

test "a run that never touched the controller stays out of the report" {
    const bank = test_dma_bank.Bank.init();
    var unit = dmac.Dmac.init(&bank);
    try std.testing.expect(unit.quiet());
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
    try std.testing.expect(!unit.quiet());
}

/// One past the last mapped byte of board RAM, so a copy aimed just below it
/// walks off the end partway through and memory refuses the rest.
const ram_edge: u32 = memmap.sram_end;

/// Channel 0 programmed for a block of `size` byte units aimed so only `fits`
/// of them have anywhere to go, armed and triggered once.
fn shortBlock(unit: *dmac.Dmac, size: u32, fits: u32) void {
    unit.write(test_at(dmac.off.dmsar), 4, source_at);
    unit.write(test_at(dmac.off.dmdar), 4, ram_edge - fits);
    unit.write(test_at(dmac.off.dmcra), 4, size << xfer.count.high_shift | size);
    unit.write(test_at(dmac.off.dmcrb), 4, 1);
    unit.write(test_at(dmac.off.dmtmd), 2, 2 << xfer.field.md_shift);
    unit.write(test_at(dmac.off.dmamd), 2, 2 << xfer.field.sm_shift | 2 << xfer.field.dm_shift);
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);
}

test "a block memory cut short keeps the units that landed, addresses over them" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    try core.write(source_at, &@as([8]u8, @splat(0x11)));
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    shortBlock(&unit, 8, 4);
    try std.testing.expectEqual(@as(u64, 4), unit.channels[test_channel].units);
    try std.testing.expectEqual(@as(u64, 4), unit.channels[test_channel].bytes);
    try std.testing.expectEqual(@as(u8, 0x11), try byteAt(core, ram_edge - 1));
    try std.testing.expectEqual(source_at + 4, unit.read(test_at(dmac.off.dmsar), 4));
    try std.testing.expectEqual(ram_edge, unit.read(test_at(dmac.off.dmdar), 4));
}

test "a block memory cut short neither ends the transfer nor pays its counts" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    shortBlock(&unit, 8, 4);
    const control = unit.read(test_at(dmac.off.dmcnt), 4);
    try std.testing.expect(control & dmac.field.dte != 0);
    try std.testing.expectEqual(@as(u32, 0), control >> 16 & dmac.field.dtif);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[test_channel].completions);
    try std.testing.expectEqual(@as(u32, 8), unit.read(test_at(dmac.off.dmcra), 4) & xfer.count.low_mask);
    try std.testing.expectEqual(@as(u32, 1), unit.read(test_at(dmac.off.dmcrb), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[test_channel].faults);
}

test "a continuous request stops at the address memory refused" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    // Normal mode, 64 units, destination one byte short of the end of RAM:
    // the first unit lands, the second is refused, and the rest of the count
    // must not be walked into the same wall.
    unit.write(test_at(dmac.off.dmsar), 4, source_at);
    unit.write(test_at(dmac.off.dmdar), 4, ram_edge - 1);
    unit.write(test_at(dmac.off.dmcra), 4, 64);
    unit.write(test_at(dmac.off.dmtmd), 2, 0);
    unit.write(test_at(dmac.off.dmamd), 2, 2 << xfer.field.sm_shift | 2 << xfer.field.dm_shift);
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    try std.testing.expectEqual(@as(u64, 1), unit.channels[test_channel].units);
    try std.testing.expectEqual(@as(u32, 63), unit.read(test_at(dmac.off.dmcra), 4) & xfer.count.low_mask);
    try std.testing.expect(unit.read(test_at(dmac.off.dmcnt), 4) & dmac.field.dte != 0);
}

test "a request nothing refuses still ends the transfer as it did" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try scene(core);
    const bank = startedBank();
    var unit = dmac.Dmac.init(&bank);
    unit.memory = core;
    programCopy(&unit, 4);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq | dmac.field.clrs);
    try std.testing.expectEqual(@as(u64, 4), unit.channels[test_channel].units);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[test_channel].faults);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[test_channel].completions);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(dmac.off.dmcnt), 4) & dmac.field.dte);
}

test {
    _ = regs;
    _ = xfer;
}

test "DMAC records real dma_transfers, dma_stall_cycles, and bus_contention_cycles" {
    var bank = test_dma_bank.Bank{};
    bank.write(test_dma_bank.win_base, 1, 1);
    var unit = dmac.Dmac.init(&bank);
    const core = try store_memory.open();
    defer store_memory.close(core);
    unit.memory = core;

    try std.testing.expectEqual(@as(u64, 0), unit.dma_transfers);
    try std.testing.expectEqual(@as(u64, 0), unit.dma_stall_cycles);
    try std.testing.expectEqual(@as(u64, 0), unit.bus_contention_cycles);

    // Arm channel 1 as a competing channel to exercise arbitration stalls.
    unit.write(dmac.channelAddress(1) + dmac.off.dmcnt, 1, dmac.field.dte);

    // Program channel 0 for a 4-byte block copy within SRAM.
    try core.writeWord(source_at, 0x1122_3344);
    unit.write(test_at(dmac.off.dmsar), 4, source_at);
    unit.write(test_at(dmac.off.dmdar), 4, source_at + 0x40);
    unit.write(test_at(dmac.off.dmcra), 4, (4 << xfer.count.high_shift) | 4);
    unit.write(test_at(dmac.off.dmcrb), 4, 1);
    unit.write(test_at(dmac.off.dmtmd), 2, 2 << xfer.field.md_shift);
    unit.write(test_at(dmac.off.dmamd), 2, (2 << xfer.field.sm_shift) | (2 << xfer.field.dm_shift));
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
    unit.write(test_at(dmac.off.dmreq), 1, dmac.field.swreq);

    const m = unit.metrics();
    try std.testing.expectEqual(@as(u64, 1), m.dma_transfers);
    try std.testing.expectEqual(@as(u64, 8), m.bus_contention_cycles);
    try std.testing.expectEqual(@as(u64, 8), m.dma_stall_cycles);
    try std.testing.expectEqual(&unit, dmac.fromBlock(unit.block()).?);
}

const dmac = @This();

const test_dma_bank = chip_root.periph.dma_bank;

const memmap = chip_root.core.memmap;

const source_at: u32 = memmap.sram_base + 0x100;

const dest_at: u32 = memmap.sram_base + 0x200;

const test_channel: usize = 0;

fn test_at(offset: u32) u32 {
    return dmac.channelAddress(test_channel) + offset;
}

/// A started module: DMAST.DMST up, the store a driver makes before arming
/// any channel and the one dev never looks at.
fn startedBank() test_dma_bank.Bank {
    var bank = test_dma_bank.Bank.init();
    bank.write(test_dma_bank.win_base, 1, test_dma_bank.field.dmst);
    return bank;
}

/// Program channel 0 for a byte copy of `count` units, both sides counting
/// up, and arm it. Nothing is triggered.
fn programCopy(unit: *dmac.Dmac, count: u32) void {
    unit.write(test_at(dmac.off.dmsar), 4, source_at);
    unit.write(test_at(dmac.off.dmdar), 4, dest_at);
    unit.write(test_at(dmac.off.dmcra), 4, count);
    unit.write(test_at(dmac.off.dmtmd), 2, 0);
    unit.write(test_at(dmac.off.dmamd), 2, 2 << xfer.field.sm_shift | 2 << xfer.field.dm_shift);
    unit.write(test_at(dmac.off.dmcnt), 1, dmac.field.dte);
}

/// A machine with board RAM and a known pattern at the source.
fn scene(core: store_memory.Guest) !void {
    var pattern: [16]u8 = undefined;
    for (&pattern, 0..) |*cell, index| {
        cell.* = @intCast(0xA0 + index);
    }
    try core.write(source_at, &pattern);
    try core.write(dest_at, &@as([16]u8, @splat(0)));
}

fn byteAt(core: store_memory.Guest, address: u32) !u8 {
    var cell: [1]u8 = undefined;
    try core.read(address, &cell);
    return cell[0];
}

test "chunked copy preserves forward-overlap pattern repeat" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var bank = dma_bank.Bank.init();
    bank.dmast = 1;
    var unit = Dmac.init(&bank);
    unit.memory = core;
    const base = memmap.sram_base + 0x2000;
    try core.write(base, &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD });
    const ch = channelAddress(0);
    unit.write(ch + off.dmsar, 4, base);
    unit.write(ch + off.dmdar, 4, base + 1);
    unit.write(ch + off.dmcra, 4, (8 << 16) | 8);
    unit.write(ch + off.dmcrb, 2, 1);
    unit.write(ch + off.dmtmd, 2, 2 << 14);
    unit.write(ch + off.dmamd, 2, (2 << 14) | (2 << 6));
    unit.write(ch + off.dmcnt, 1, 1);
    unit.write(ch + off.dmreq, 1, 1);
    var out: [9]u8 = undefined;
    try core.read(base, &out);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA, 0xAA }, &out);
}

test {
    _ = dma_copy;
}
