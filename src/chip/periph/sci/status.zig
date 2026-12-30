//! SCI_B status registers (CSR, FRSR, FTSR) and clear strobes (CFCLR, FFCLR).
//!
//! Supports sub-word/byte reads (e.g., TDRE b29, TEND b30, RDRF b31 in CSR+3;
//! RXDMON b15 in CSR+0). Direct writes to CSR/FRSR/FTSR are refused and
//! counted. CFCLR/FFCLR accept write-1-to-clear strobes; ORER (b24, HUM Ch
//! 38.2.17/24) latches on receive-ring overflow and clears only via CFCLR.ORERC.
//! ORER, PER (b27), and FER (b28) latch in error_latches.zig and clear via CFCLR.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// The offsets this file owns inside a channel's 0x100 window.
pub const off = struct {
    pub const csr: u32 = 0x48;
    pub const frsr: u32 = 0x50;
    pub const ftsr: u32 = 0x54;
    pub const cfclr: u32 = 0x68;
    pub const ffclr: u32 = 0x70;
};

/// CSR status bits (ra8_sci_csr_bit_t).
pub const csr = struct {
    pub const rxdmon: u32 = 0x0000_8000;
    pub const orer: u32 = 0x0100_0000;
    pub const per: u32 = 0x0800_0000;
    pub const fer: u32 = 0x1000_0000;
    pub const tdre: u32 = 0x2000_0000;
    pub const tend: u32 = 0x4000_0000;
    pub const rdrf: u32 = 0x8000_0000;
};

/// CFCLR clear lines. Only the one over a flag this model latches is named:
/// the rest clear derived bits and are accepted with nothing to do.
pub const cfclr = struct {
    pub const orerc: u32 = 0x0100_0000;
    pub const perc: u32 = 0x0800_0000;
    pub const ferc: u32 = 0x1000_0000;
};

/// The bits a read of FRSR or FTSR reports.
pub const fifo = struct {
    pub const frsr_dr: u32 = 0x0000_0001;
    pub const frsr_rdf: u32 = 0x0000_0040;
    pub const ftsr_tdfe: u32 = 0x0000_0040;
};

/// CSR as firmware reads it. The transmitter is always drained in this model,
/// because there is no baud-rate clock in an instruction-stepped emulator, so
/// TDRE and TEND read set; RXDMON idles high the way an unloaded line does;
/// and RDRF is a fact about the receive queue rather than a value a driver
/// wrote.
pub fn common(readable: bool) u32 {
    const idle = csr.tdre | csr.tend | csr.rxdmon;
    return if (readable) idle | csr.rdrf else idle;
}

/// Whether a store to CFCLR asks for the overrun latch to come down. The
/// value the ACCESS carries decides it, never the register's own shadow:
/// CFCLR reads as zero, so there is no shadow to consult.
pub fn clearsOverrun(value: u32) bool {
    return value & cfclr.orerc != 0;
}

pub fn clearsParity(value: u32) bool {
    return value & cfclr.perc != 0;
}

pub fn clearsFraming(value: u32) bool {
    return value & cfclr.ferc != 0;
}

/// FRSR: the receive FIFO reports a byte waiting exactly when the queue has
/// one and the receiver is enabled to hear it.
pub fn receive(readable: bool) u32 {
    return if (readable) fifo.frsr_dr | fifo.frsr_rdf else 0;
}

/// FTSR: the transmit FIFO is always empty here, for the same reason TDRE is
/// always set.
pub const transmit: u32 = fifo.ftsr_tdfe;

/// Whether a word in the channel window is one the controller owns, so a
/// store to it is a refusal rather than a value.
pub fn readOnly(word: u32) bool {
    return word == off.csr or word == off.frsr or word == off.ftsr;
}

/// Whether a word is one of the write-1-to-clear strobes, which take a store
/// and do nothing with it.
fn clearStrobe(word: u32) bool {
    return word == off.cfclr or word == off.ffclr;
}

const status = chip_root.periph.sci.status;

test "CSR idles with the transmitter drained and the line high" {
    const idle = status.common(false);
    try std.testing.expect(idle & status.csr.tdre != 0);
    try std.testing.expect(idle & status.csr.tend != 0);
    try std.testing.expect(idle & status.csr.rxdmon != 0);
    try std.testing.expectEqual(@as(u32, 0), idle & status.csr.rdrf);
}

test "RDRF follows the receive queue rather than a value firmware wrote" {
    try std.testing.expect(status.common(true) & status.csr.rdrf != 0);
}

test "FRSR reports a byte waiting only when one is" {
    try std.testing.expectEqual(@as(u32, 0), status.receive(false));
    const waiting = status.receive(true);
    try std.testing.expect(waiting & status.fifo.frsr_dr != 0);
    try std.testing.expect(waiting & status.fifo.frsr_rdf != 0);
}

test "the transmit FIFO reads empty, the same reason TDRE reads set" {
    try std.testing.expect(status.transmit & status.fifo.ftsr_tdfe != 0);
}

test "FER and PER read clear because nothing here can raise one" {
    // No baud clock to frame against, no line to hear noise on. A driver's
    // error path is never entered on an invented fault. ORER is different:
    // the receive ring really does overrun, so it has its own tests.
    const fer_per: u32 = 0x1000_0000 | 0x0800_0000;
    try std.testing.expectEqual(@as(u32, 0), status.common(true) & fer_per);
}

test "CSR on its own carries no error flag: those are the channel's latches" {
    try std.testing.expectEqual(@as(u32, 0), status.common(true) & status.csr.orer);
}

test "ORER sits at bit 24, where ra8_sci_get_errors looks for it" {
    try std.testing.expectEqual(@as(u32, 1) << 24, status.csr.orer);
    try std.testing.expectEqual(@as(u32, 1) << 24, status.cfclr.orerc);
}

test "only a store carrying ORERC asks for the latch to come down" {
    try std.testing.expect(status.clearsOverrun(status.cfclr.orerc));
    // ra8_hal/sci.zig's ra8_sci_cfclr_default, which clears every W1C bit.
    try std.testing.expect(status.clearsOverrun(0x9D07_0010));
    try std.testing.expect(!status.clearsOverrun(0));
    // TDREC and RDRFC alone leave a latched overrun standing.
    try std.testing.expect(!status.clearsOverrun(0x9C07_0010 & ~@as(u32, 1 << 24)));
}

test "the status words are the controller's and the strobes are not" {
    try std.testing.expect(status.readOnly(status.off.csr));
    try std.testing.expect(status.readOnly(status.off.frsr));
    try std.testing.expect(status.readOnly(status.off.ftsr));
    try std.testing.expect(!status.readOnly(status.off.cfclr));
    try std.testing.expect(!status.readOnly(status.off.ffclr));
    try std.testing.expect(status.clearStrobe(status.off.cfclr));
    try std.testing.expect(status.clearStrobe(status.off.ffclr));
    try std.testing.expect(!status.clearStrobe(status.off.csr));
}
