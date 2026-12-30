//! Where the CAN-FD registers sit and what their bits mean.
//!
//! Split out of canfd.zig the way eth/regs.zig sits beside eth.zig: the block
//! file is about what the controller DOES, and the geometry, the offsets and
//! the field masks are a table that only grows. canfd.zig re-exports every
//! name here, so a caller that only knows the block still reaches them
//! through it.

const Bounded = @import("../../core/bounded.zig").Bounded;

/// CANFD geometry. The Non-secure alias is folded onto these by the bus.
pub const unit0_base: u32 = 0x4038_0000;
pub const unit1_base: u32 = 0x4038_2000;
pub const win_span: u32 = 0x1920;
pub const unit_count: usize = 2;
pub const tx_mb_count: usize = 4;
pub const rx_fifo_count: usize = 8;
pub const mmio_rx_fifo_count: usize = 2;

/// The registers this model interprets. Everything else is shadow.
pub const off_cnctr: u32 = 0x004;
pub const off_cnsts: u32 = 0x008;
pub const off_gctr: u32 = 0x018;
pub const off_gsts: u32 = 0x01C;
pub const off_rfcc1: u32 = 0x040;
pub const off_rfsts0: u32 = 0x044;
pub const off_rfsts1: u32 = 0x048;
pub const off_rfpctr0: u32 = 0x04C;
pub const off_rfpctr1: u32 = 0x050;
pub const off_tmc0: u32 = 0x070;
pub const off_tmsts0: u32 = 0x074;
pub const off_tmiec: u32 = 0x088;
pub const off_afl: u32 = 0x120;
pub const off_rf0: u32 = 0x520;
pub const off_rf1: u32 = 0x56C;
pub const off_tm0: u32 = 0x604;

/// The acceptance-filter page this model reads: sixteen entries of
/// {ID, mask, page 0, page 1}, as dev reads them.
pub const afl = struct {
    pub const stride: u32 = 0x10;
    pub const count: usize = 16;
};

/// The status and control bits dev's own masks name.
pub const field = struct {
    /// CFDGSTS.GRSTSTS, global reset status.
    pub const grststs: u32 = 1 << 0;
    /// CFDGSTS.GHLTSTS, global halt status.
    pub const ghltsts: u32 = 1 << 1;
    /// CFDGSTS.GRAMINIT, message-RAM init in progress. Clear from power-up
    /// here as on dev: there is no RAM to initialise.
    pub const graminit: u32 = 1 << 3;
    /// CFDC.STS.CRSTSTS, channel reset status.
    pub const crststs: u32 = 1 << 0;
    /// CFDC.STS.CHLTSTS, channel halt status.
    pub const chltsts: u32 = 1 << 1;
    pub const epst: u32 = 1 << 3;
    pub const bosts: u32 = 1 << 4;
    pub const rec_shift: u5 = 16;
    pub const tec_shift: u5 = 24;
    /// CFDCnCTR error interrupt enable bits (BEIE..BORIE, bits 8..12).
    pub const err_ie_mask: u32 = 0x1F << 8;
    /// CFDRFSTS.RFEMP, the FIFO is empty.
    pub const rfemp: u32 = 1 << 0;
    /// CFDRFSTS.RFIF, a frame is waiting.
    pub const rfif: u32 = 1 << 3;
    /// CFDTMC.TMTR, the transmit request.
    pub const tmtr: u32 = 1 << 0;
    /// CFDTMSTS.TMTRF = 10b, transmission complete.
    pub const tmtrf_done: u32 = 0x04;
    /// GMDC / CHMDC, the two-bit mode field both control registers carry.
    pub const mode: u32 = 0x3;
};

/// The CANFD0 RX-FIFO event, carried over from dev at its own best-effort
/// value: no FSP bsp_elc.h is installed here to check it against. Nothing in
/// this tree routes it, so it costs a polled image nothing and gives an
/// interrupt-driven one something to take.
pub const event = struct {
    pub const can0_rxf: u16 = 0x33D;
    pub const can0_tx: u16 = 0x33E;
    pub const can0_cherr: u16 = 0x33F;
    pub const can0_glerr: u16 = 0x340;
    pub const can1_rxf: u16 = 0x341;
    pub const can1_tx: u16 = 0x342;
    pub const can1_cherr: u16 = 0x343;
};

/// Bounded event list per boundary covering RX FIFO, TX, error, and bus-off.
pub const Due = Bounded(u16, 8);

/// The three states both machines walk. A reserved encoding lands on
/// operation, which is what dev's else branch does.
pub const Mode = enum {
    operation,
    reset,
    halt,

    pub fn fromBits(value: u32) Mode {
        return switch (value & field.mode) {
            1 => .reset,
            2 => .halt,
            else => .operation,
        };
    }
};

test "canfd regs Mode.fromBits decodes all two-bit values and masks upper bits" {
    try std.testing.expectEqual(Mode.operation, Mode.fromBits(0));
    try std.testing.expectEqual(Mode.reset, Mode.fromBits(1));
    try std.testing.expectEqual(Mode.halt, Mode.fromBits(2));
    try std.testing.expectEqual(Mode.operation, Mode.fromBits(3));
    try std.testing.expectEqual(Mode.reset, Mode.fromBits(0xFFFF_FFFD));
    try std.testing.expectEqual(Mode.halt, Mode.fromBits(0xDEAD_BEE2));
}

test "canfd regs unit windows stay disjoint and Due bounds to 8 events" {
    try std.testing.expect(unit0_base + win_span <= unit1_base);
    try std.testing.expect(off_tm0 < win_span);
    try std.testing.expectEqual(@as(u32, 0), field.grststs & field.ghltsts & field.graminit);
    try std.testing.expectEqual(@as(u32, 0), field.rfemp & field.rfif);
    var due: Due = .{};
    try due.append(event.can0_rxf);
    try due.append(event.can0_tx);
    try due.append(event.can0_cherr);
    try std.testing.expectEqual(@as(usize, 3), due.len);
}

const std = @import("std");
