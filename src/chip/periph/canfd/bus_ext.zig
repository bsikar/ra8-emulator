//! External CAN-FD bus hook, TX mailboxes MB1..3, and RX FIFOs 1..7.
//!
//! Keeps Unit's existing MB0 (`tmc`/`tx`) and RX FIFO 0 (`queue`/`rx`/`rx_sts`)
//! fields intact for CLI reports and existing tests, while extending Canfd to
//! all 4 TX mailboxes, 8 RX FIFOs (with AFL P1[7:0] routing), and an external
//! frame TX/RX bus hook.
const std = @import("std");

const fifo = @import("fifo.zig");
const lanes = @import("../lanes.zig");
const regs = @import("regs.zig");
const rx = @import("rx/rx.zig");
const tx_status = @import("tx_status.zig");

pub const frame_span: u32 = @as(u32, fifo.frame_words) * 4;

/// External CAN-FD bus transceiver hook.
pub const BusHook = struct {
    ctx: *anyopaque,
    txFn: *const fn (*anyopaque, usize, *const fifo.Frame) void,
    /// When false, TX frames go to the external bus only (no internal loopback).
    loopback: bool = true,

    pub fn transmit(self: BusHook, unit: usize, frame: *const fifo.Frame) void {
        self.txFn(self.ctx, unit, frame);
    }
};

/// One additional RX FIFO slot (indices 1..7).
pub const RxSlot = struct {
    queue: fifo.Fifo = .{},
    cfg: rx.config.Config = .{},
    sts: rx.status.Status = .{},

    pub fn quiet(self: *const RxSlot) bool {
        return self.queue.empty() and self.cfg.quiet() and self.sts.quiet();
    }

    pub fn statusWord(self: *const RxSlot) u32 {
        return self.sts.read(self.queue.empty(), self.queue.full());
    }
};

/// Additional TX mailboxes MB1..3 (bytes 1..3 of CFDTMC/CFDTMSTS).
pub const ExtraTx = struct {
    tmc: [3]u8 = .{ 0, 0, 0 },
    sts: [3]tx_status.Status = .{ .{}, .{}, .{} },

    pub fn quiet(self: *const ExtraTx) bool {
        for (self.tmc) |b| if (b != 0) return false;
        for (self.sts) |st| if (!st.quiet()) return false;
        return true;
    }

    pub fn packTmc(self: *const ExtraTx, mb0: u32) u32 {
        return (mb0 & 0xFF) |
            (@as(u32, self.tmc[0]) << 8) |
            (@as(u32, self.tmc[1]) << 16) |
            (@as(u32, self.tmc[2]) << 24);
    }

    pub fn packSts(self: *const ExtraTx, mb0: u32) u32 {
        return (mb0 & 0xFF) |
            ((self.sts[0].word & 0xFF) << 8) |
            ((self.sts[1].word & 0xFF) << 16) |
            ((self.sts[2].word & 0xFF) << 24);
    }

    pub fn storeSts(self: *ExtraTx, mb0: *tx_status.Status, byte: u32, width: u3, value: u32) void {
        const merged = lanes.merge(self.packSts(mb0.word), byte, width, value);
        const named = lanes.named(byte, width);
        if (named & 0x0000_00FF != 0) mb0.store(merged & 0xFF);
        for (0..3) |i| {
            const shift: u5 = @intCast((i + 1) * 8);
            if (named & (@as(u32, 0xFF) << shift) != 0) {
                self.sts[i].store((merged >> shift) & 0xFF);
            }
        }
    }

    pub fn storeTmc(self: *ExtraTx, mb0: *u32, byte: u32, width: u3, value: u32) u4 {
        const merged = lanes.merge(self.packTmc(mb0.*), byte, width, value);
        mb0.* = merged & 0xFF;
        for (0..3) |i| {
            self.tmc[i] = @truncate(merged >> @intCast((i + 1) * 8));
        }
        var req: u4 = 0;
        for (0..regs.tx_mb_count) |mb| {
            const v: u32 = if (mb == 0) mb0.* else self.tmc[mb - 1];
            if (v & regs.field.tmtr != 0) req |= @as(u4, 1) << @intCast(mb);
        }
        return req;
    }

    pub fn clearTmtr(self: *ExtraTx, mb0: *u32, mb: usize) void {
        if (mb == 0) mb0.* &= ~regs.field.tmtr else self.tmc[mb - 1] &= ~@as(u8, @truncate(regs.field.tmtr));
    }

    pub fn statusSlot(self: *ExtraTx, mb0: *tx_status.Status, mb: usize) *tx_status.Status {
        return if (mb == 0) mb0 else &self.sts[mb - 1];
    }
};

pub fn mbOffset(mb: usize) u32 {
    return regs.off_tm0 + @as(u32, @intCast(mb)) * frame_span;
}

pub fn rfOffset(index: usize) u32 {
    return regs.off_rf0 + @as(u32, @intCast(index)) * frame_span;
}

/// Mask of destination RX FIFOs [0..7] from an AFL entry's P1 word.
/// An all-zero P1 defaults to FIFO 0 so legacy filters continue to target FIFO 0.
pub fn fifoMaskFromP1(p1: u32) u8 {
    const bits: u8 = @truncate(p1 & 0xFF);
    return if (bits == 0) 0x01 else bits;
}

test "ExtraTx packs all 4 mailbox bytes cleanly" {
    var tx: ExtraTx = .{};
    tx.tmc = .{ 0x01, 0x02, 0x03 };
    tx.sts[0].complete();
    tx.sts[2].complete();
    try std.testing.expectEqual(@as(u32, 0x0302_01AA), tx.packTmc(0xAA));
    try std.testing.expectEqual(@as(u32, 0x0400_0404), tx.packSts(0x04));
}

test "fifoMaskFromP1 defaults empty P1 to FIFO 0 and preserves explicit bits" {
    try std.testing.expectEqual(@as(u8, 0x01), fifoMaskFromP1(0));
    try std.testing.expectEqual(@as(u8, 0x82), fifoMaskFromP1(0x82));
}
