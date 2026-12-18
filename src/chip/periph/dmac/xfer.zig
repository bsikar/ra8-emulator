//! The DMAC channel plan: what one channel's registers say a request should
//! move, decoded in one place so src/chip/periph/dmac/dmac.zig stays a register window
//! and a trigger path. Same split drw/drw.zig and drw/blend.zig, and
//! dtc/dtc.zig and dtc/xfer.zig, have.
//!
//! Unlike the DTC, the DMAC keeps its whole descriptor in its own registers:
//! DMSAR, DMDAR, DMCRA, DMCRB, DMTMD and DMAMD are the transfer, so nothing
//! here reads memory. What a request actually copies is decided by three
//! fields: DMTMD.MD says how much one request is worth, DMTMD.SZ says how
//! wide a unit is, and DMAMD.SM/DM say what happens to each address after a
//! unit goes past.

const std = @import("std");

/// Register field positions (ra8_dmac_regs.h, board_periph_dmac.c on dev).
pub const field = struct {
    /// DMTMD.MD[15:14]: normal, repeat or block.
    pub const md_shift: u5 = 14;
    /// DMTMD.SZ[9:8]: the unit width.
    pub const sz_shift: u5 = 8;
    /// DMAMD.SM[15:14]: source address update.
    pub const sm_shift: u5 = 14;
    /// DMAMD.DM[7:6]: destination address update.
    pub const dm_shift: u5 = 6;
    /// Every one of the four is two bits wide.
    pub const two: u32 = 0x3;
};

/// DMCRA holds two counts: DMCRAL[9:0] is the running count and DMCRAH[25:16]
/// is the block size. DMCRB is the block count.
pub const count = struct {
    pub const low_mask: u32 = 0x3FF;
    pub const high_shift: u5 = 16;
    pub const block_mask: u32 = 0xFFFF;
    /// A ten-bit count field of zero means the whole field, not none.
    pub const wrap: u32 = 1024;
};

/// DMTMD.MD: how much one transfer request is worth.
pub const Mode = enum(u2) { normal, repeat, block, reserved };

/// DMTMD.SZ: the unit a transfer moves.
pub const Width = enum(u2) { byte, half, word, reserved };

/// DMAMD.SM / DMAMD.DM: what happens to an address after each unit.
pub const Addressing = enum(u2) { fixed, offset, increment, decrement };

/// A channel configuration this model will not invent a transfer for. Each is
/// declined out loud rather than approximated, so an app relying on one goes
/// visibly nowhere here instead of passing on bytes a bench would not move.
pub const Unsupported = enum {
    /// MD = 01. Repeat mode reloads its count and its address forever; which
    /// side reloads depends on the repeat area, and that is not modelled.
    repeat_mode,
    /// MD = 11 is reserved.
    reserved_mode,
    /// SZ = 11 is reserved: there is no unit width to move.
    reserved_width,
    /// SM or DM = 01 adds DMOFR to the address after each unit, and DMOFR is
    /// stored here and never applied.
    offset_addressing,
};

/// One channel's decoded transfer shape.
pub const Plan = struct {
    mode: Mode,
    width: Width,
    source: Addressing,
    destination: Addressing,

    pub fn decode(dmtmd: u16, dmamd: u16) Plan {
        return .{
            .mode = @fromBackingInt(@intCast(@as(u2, @truncate(dmtmd >> field.md_shift)))),
            .width = @fromBackingInt(@intCast(@as(u2, @truncate(dmtmd >> field.sz_shift)))),
            .source = @fromBackingInt(@intCast(@as(u2, @truncate(dmamd >> field.sm_shift)))),
            .destination = @fromBackingInt(@intCast(@as(u2, @truncate(dmamd >> field.dm_shift)))),
        };
    }

    /// Bytes in one unit. Zero only for the reserved width, which is refused
    /// before anything moves.
    pub fn unit(self: Plan) u32 {
        return switch (self.width) {
            .byte => 1,
            .half => 2,
            .word => 4,
            .reserved => 0,
        };
    }

    /// Units ONE request is worth. This is the line dev gets wrong: it copies
    /// the whole count on the first trigger whatever the mode says, so a
    /// normal-mode channel that silicon drains one unit per request lands its
    /// entire buffer there off a single DMREQ.SWREQ store.
    pub fn burst(self: Plan, block_size: u32) u32 {
        return if (self.mode == .block) block_size else 1;
    }

    /// What an address does after a unit. dev only recognises increment, so a
    /// descending copy writes the same address every unit there.
    pub fn step(self: Plan, which: Addressing) i64 {
        const width: i64 = @intCast(self.unit());
        return switch (which) {
            .increment => width,
            .decrement => -width,
            .fixed, .offset => 0,
        };
    }

    pub fn unsupported(self: Plan) ?Unsupported {
        if (self.mode == .repeat) return .repeat_mode;
        if (self.mode == .reserved) return .reserved_mode;
        if (self.width == .reserved) return .reserved_width;
        if (self.source == .offset or self.destination == .offset) return .offset_addressing;
        return null;
    }
};

/// DMCRAL as the channel latches it when DMCNT.DTE goes up.
pub fn latchedCount(dmcra: u32) u32 {
    const low = dmcra & count.low_mask;
    return if (low == 0) count.wrap else low;
}

/// DMCRAH, the block size in block mode. Zero means the whole field here too.
pub fn blockSize(dmcra: u32) u32 {
    const high = (dmcra >> count.high_shift) & count.low_mask;
    return if (high == 0) count.wrap else high;
}

/// DMCRB, the number of blocks. Zero blocks is one block: a channel armed in
/// block mode without DMCRB still transfers once.
pub fn latchedBlocks(dmcrb: u32) u32 {
    const blocks = dmcrb & count.block_mask;
    return if (blocks == 0) 1 else blocks;
}

/// DMCRA with a new running count in the low field, the high half untouched.
pub fn withCount(dmcra: u32, remaining: u32) u32 {
    return (dmcra & ~count.low_mask) | (remaining & count.low_mask);
}

/// Walk an address by a signed step, wrapping the way a 32-bit register does.
pub fn walk(address: u32, delta: i64) u32 {
    const signed: i64 = @as(i64, address) + delta;
    return @truncate(@as(u64, @bitCast(signed)));
}

const xfer = @This();

/// DMTMD for a given mode and width, the fields a driver actually sets.
fn tmd(mode: u16, width: u16) u16 {
    return mode << xfer.field.md_shift | width << xfer.field.sz_shift;
}

/// DMAMD for a source and destination address mode.
fn amd(source: u16, destination: u16) u16 {
    return source << xfer.field.sm_shift | destination << xfer.field.dm_shift;
}

/// The memcopy demo's channel: normal mode, byte units, both sides counting up.
const memcopy = xfer.Plan{
    .mode = .normal,
    .width = .byte,
    .source = .increment,
    .destination = .increment,
};

test "a plan decodes out of DMTMD and DMAMD" {
    const plan = xfer.Plan.decode(tmd(0, 2), amd(2, 2));
    try std.testing.expectEqual(xfer.Mode.normal, plan.mode);
    try std.testing.expectEqual(xfer.Width.word, plan.width);
    try std.testing.expectEqual(xfer.Addressing.increment, plan.source);
    try std.testing.expectEqual(xfer.Addressing.increment, plan.destination);
}

test "the source and destination modes come from different fields" {
    const plan = xfer.Plan.decode(tmd(0, 0), amd(3, 0));
    try std.testing.expectEqual(xfer.Addressing.decrement, plan.source);
    try std.testing.expectEqual(xfer.Addressing.fixed, plan.destination);
}

test "DMTMD.SZ picks the unit width" {
    try std.testing.expectEqual(@as(u32, 1), xfer.Plan.decode(tmd(0, 0), 0).unit());
    try std.testing.expectEqual(@as(u32, 2), xfer.Plan.decode(tmd(0, 1), 0).unit());
    try std.testing.expectEqual(@as(u32, 4), xfer.Plan.decode(tmd(0, 2), 0).unit());
}

test "a normal-mode request is worth one unit, not the whole count" {
    try std.testing.expectEqual(@as(u32, 1), memcopy.burst(64));
}

test "a block-mode request is worth one block" {
    const plan = xfer.Plan.decode(tmd(2, 0), amd(2, 2));
    try std.testing.expectEqual(@as(u32, 64), plan.burst(64));
}

test "an incrementing address steps forward by the unit width" {
    const plan = xfer.Plan.decode(tmd(0, 2), amd(2, 2));
    try std.testing.expectEqual(@as(i64, 4), plan.step(plan.source));
}

test "a decrementing address steps back, which dev treats as fixed" {
    const plan = xfer.Plan.decode(tmd(0, 1), amd(3, 3));
    try std.testing.expectEqual(@as(i64, -2), plan.step(plan.source));
    try std.testing.expectEqual(@as(i64, -2), plan.step(plan.destination));
}

test "a fixed address does not move, which is how a FIFO is fed" {
    const plan = xfer.Plan.decode(tmd(0, 0), amd(2, 0));
    try std.testing.expectEqual(@as(i64, 1), plan.step(plan.source));
    try std.testing.expectEqual(@as(i64, 0), plan.step(plan.destination));
}

test "repeat mode is declined rather than approximated" {
    const plan = xfer.Plan.decode(tmd(1, 0), amd(2, 2));
    try std.testing.expectEqual(xfer.Unsupported.repeat_mode, plan.unsupported().?);
}

test "the reserved mode and the reserved width are declined" {
    try std.testing.expectEqual(
        xfer.Unsupported.reserved_mode,
        xfer.Plan.decode(tmd(3, 0), 0).unsupported().?,
    );
    try std.testing.expectEqual(
        xfer.Unsupported.reserved_width,
        xfer.Plan.decode(tmd(0, 3), 0).unsupported().?,
    );
}

test "offset addressing is declined because DMOFR is never applied" {
    const plan = xfer.Plan.decode(tmd(0, 0), amd(1, 2));
    try std.testing.expectEqual(xfer.Unsupported.offset_addressing, plan.unsupported().?);
}

test "the memcopy shape is supported" {
    try std.testing.expect(memcopy.unsupported() == null);
}

test "DMCRAL of zero is a full count, not an empty one" {
    try std.testing.expectEqual(@as(u32, 16), xfer.latchedCount(16));
    try std.testing.expectEqual(xfer.count.wrap, xfer.latchedCount(0));
}

test "DMCRAH is the block size and lives in the high half" {
    try std.testing.expectEqual(@as(u32, 8), xfer.blockSize(8 << xfer.count.high_shift | 4));
    try std.testing.expectEqual(xfer.count.wrap, xfer.blockSize(4));
}

test "a channel armed without DMCRB still transfers one block" {
    try std.testing.expectEqual(@as(u32, 1), xfer.latchedBlocks(0));
    try std.testing.expectEqual(@as(u32, 3), xfer.latchedBlocks(3));
}

test "a running count goes back into DMCRA without touching the block size" {
    const dmcra: u32 = 8 << xfer.count.high_shift | 64;
    try std.testing.expectEqual(
        @as(u32, 8 << xfer.count.high_shift | 7),
        xfer.withCount(dmcra, 7),
    );
}

test "walking an address takes a signed step and wraps like the register" {
    try std.testing.expectEqual(@as(u32, 0x2000_0004), xfer.walk(0x2000_0000, 4));
    try std.testing.expectEqual(@as(u32, 0x1FFF_FFFC), xfer.walk(0x2000_0000, -4));
    try std.testing.expectEqual(@as(u32, 0), xfer.walk(0xFFFF_FFFF, 1));
}
