//! The SSIE transmit staging FIFO: how many samples it holds, what SSIFSR
//! reports about that, and what a reset does to it.
//!
//! Split out of src/chip/periph/ssie/ssie.zig, which models the handshake and the
//! sample stream. This file owns the part a driver uses for flow control.
//!
//! THE DEPTH IS THE PART'S, NOT A NUMBER THIS MODEL PICKED. ra8_hal/regs/ssie.zig
//! on ra8-firmware's zig/dev carries `ra8_ssie_fifo_depth = 32`, a 32-stage
//! FIFO per direction (HUM Ch 46.2.4 p 3083). The old model staged eight and
//! said so in its own header, so a driver priming a full FIFO lost three
//! quarters of what it wrote.
//!
//! SSIFSR CARRIES THE COUNT, NOT JUST THE EMPTY FLAG. TDC[5:0] sits at bits
//! 29..24 and RDC[5:0] at 13..8 (ra8_hal/regs/ssie.zig ra8_ssie_mask_tdc /
//! ra8_ssie_shift_tdc). That field is what `ra8_ssie_write_buffer` reads
//! before every store: it breaks out of its loop the moment TDC reaches the
//! depth, so a model answering a flat zero tells the driver there is room
//! forever and the samples past the last stage go on the floor while the
//! driver reports them written.
//!
//! A RESET EMPTIES IT. SSIFCR's RFRST (bit 0) and TFRST (bit 1) are the FIFO
//! resets (HUM Ch 46.2.3 p 3077). `internal_pulse_fifo_reset` in ra8_hal/ssie.zig
//! asserts both and clears them again on every start, so a channel restarted
//! after a reconfiguration begins with an empty FIFO rather than draining
//! samples staged for the setup it just replaced.
//!
//! NOT MODELLED, AND NOT GUESSED: holding a reset bit asserted. Neither tree
//! says whether a FIFO stays clamped while RFRST or TFRST reads 1, and the
//! driver only ever pulses them, so the flush happens on the write that
//! asserts the bit and the bit is then just a bit. Nor are the bits
//! self-clearing here: the driver writes them back to zero itself, and
//! nothing in either tree says the hardware would have.
//!
//! NOT MODELLED EITHER: RDC. There is no receive source in this model, so the
//! count is always zero; the field is named here so the read path packs it in
//! the right place when one arrives, not because a value is being invented.

const std = @import("std");

/// Stages per direction (ra8_hal/regs/ssie.zig ra8_ssie_fifo_depth).
pub const depth = struct {
    pub const stages: usize = 32;
};

/// SSIFSR fields (HUM Ch 46.2.4 p 3083).
pub const status = struct {
    pub const rdf: u32 = 0x0000_0001;
    const rdc_mask: u32 = 0x0000_3F00;
    const rdc_shift: u5 = 8;
    pub const tde: u32 = 0x0001_0000;
    pub const tdc_mask: u32 = 0x3F00_0000;
    const tdc_shift: u5 = 24;
};

/// SSIFCR's FIFO resets (HUM Ch 46.2.3 p 3077).
pub const reset = struct {
    pub const receive: u32 = 0x0000_0001;
    pub const transmit: u32 = 0x0000_0002;
    pub const both: u32 = receive | transmit;
};

/// The samples a channel is holding, oldest first, plus what the run should
/// be told about the ones it could not hold.
pub const Stage = struct {
    samples: [depth.stages]u32 = @splat(0),
    held: usize = 0,
    /// Stores that arrived with every stage full.
    overruns: u32 = 0,
    /// Samples a TFRST threw away before they were ever shifted out.
    discarded: u32 = 0,

    pub fn quiet(self: *const Stage) bool {
        return self.held == 0 and self.overruns == 0 and self.discarded == 0;
    }

    pub fn empty(self: *const Stage) bool {
        return self.held == 0;
    }

    pub fn full(self: *const Stage) bool {
        return self.held >= depth.stages;
    }

    /// Stage one sample. False means the FIFO was full and the store is gone,
    /// which is the overrun a driver reading TDC would have avoided.
    pub fn push(self: *Stage, sample: u32) bool {
        if (self.full()) {
            self.overruns +%= 1;
            return false;
        }
        self.samples[self.held] = sample;
        self.held += 1;
        return true;
    }

    /// What is waiting, oldest first.
    pub fn pop(self: *Stage) ?u32 {
        if (self.held == 0) return null;
        const first = self.samples[0];
        for (1..self.held) |i| {
            self.samples[i - 1] = self.samples[i];
        }
        self.held -= 1;
        return first;
    }

    pub fn pending(self: *const Stage) []const u32 {
        return self.samples[0..self.held];
    }

    /// Empty it because the samples went somewhere: a drain, not a loss.
    pub fn clear(self: *Stage) void {
        self.held = 0;
    }

    /// Empty it because TFRST said so. Whatever was waiting is lost, and that
    /// is worth counting: it is a stream the firmware thought it had queued.
    pub fn flush(self: *Stage) void {
        self.discarded +%= @intCast(self.held);
        self.held = 0;
    }
};

/// The stage count packed where SSIFSR.TDC reports it. The field is six bits
/// and the FIFO is 32 stages deep, so a full FIFO reads 32 and nothing can
/// overflow the field.
pub fn transmitCount(held: usize) u32 {
    const capped: u32 = @intCast(@min(held, depth.stages));
    return (capped << status.tdc_shift) & status.tdc_mask;
}

/// The same for the receive side, so the read path has one place to change
/// when a receive source lands.
pub fn receiveCount(held: usize) u32 {
    const capped: u32 = @intCast(@min(held, depth.stages));
    return (capped << status.rdc_shift) & status.rdc_mask;
}

/// The reset bits a write asserts that were not already set. Only a rising
/// edge flushes, so a driver leaving a bit set does not re-empty the FIFO on
/// every later store to SSIFCR.
pub fn asserted(before: u32, after: u32) u32 {
    return after & ~before & reset.both;
}

const testing = std.testing;

const fifo = @This();

test "a fresh stage is quiet and empty" {
    const stage = fifo.Stage{};
    try testing.expect(stage.quiet());
    try testing.expect(stage.empty());
    try testing.expect(!stage.full());
}

test "the depth is the part's thirty-two stages" {
    try testing.expectEqual(@as(usize, 32), fifo.depth.stages);
}

test "a push holds the sample" {
    var stage = fifo.Stage{};
    try testing.expect(stage.push(0xABCD));
    try testing.expectEqual(@as(usize, 1), stage.held);
    try testing.expect(!stage.empty());
    try testing.expectEqual(@as(u32, 0xABCD), stage.pending()[0]);
}

test "pushes stay in order, oldest first" {
    var stage = fifo.Stage{};
    for (0..4) |i| {
        _ = stage.push(@intCast(i + 1));
    }
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, stage.pending());
}

test "the stage fills to the depth and no further" {
    var stage = fifo.Stage{};
    for (0..fifo.depth.stages) |i| {
        try testing.expect(stage.push(@intCast(i)));
    }
    try testing.expect(stage.full());
    try testing.expect(!stage.push(0xDEAD));
    try testing.expectEqual(@as(usize, fifo.depth.stages), stage.held);
}

test "a store past the last stage is counted as an overrun" {
    var stage = fifo.Stage{};
    for (0..fifo.depth.stages + 3) |i| {
        _ = stage.push(@intCast(i));
    }
    try testing.expectEqual(@as(u32, 3), stage.overruns);
    try testing.expect(!stage.quiet());
}

test "a drain empties without counting a loss" {
    var stage = fifo.Stage{};
    _ = stage.push(1);
    _ = stage.push(2);
    stage.clear();
    try testing.expect(stage.empty());
    try testing.expectEqual(@as(u32, 0), stage.discarded);
}

test "a flush counts what it threw away" {
    var stage = fifo.Stage{};
    for (0..5) |i| {
        _ = stage.push(@intCast(i));
    }
    stage.flush();
    try testing.expect(stage.empty());
    try testing.expectEqual(@as(u32, 5), stage.discarded);
}

test "a flush of an empty stage discards nothing" {
    var stage = fifo.Stage{};
    stage.flush();
    try testing.expectEqual(@as(u32, 0), stage.discarded);
    try testing.expect(stage.quiet());
}

test "an empty FIFO reports a zero transmit count" {
    try testing.expectEqual(@as(u32, 0), fifo.transmitCount(0));
}

test "the transmit count lands in TDC" {
    try testing.expectEqual(@as(u32, 0x0100_0000), fifo.transmitCount(1));
    try testing.expectEqual(@as(u32, 0x0500_0000), fifo.transmitCount(5));
}

test "a full FIFO reads the depth in TDC and stays inside the field" {
    const packed_count = fifo.transmitCount(fifo.depth.stages);
    try testing.expectEqual(@as(u32, 0x2000_0000), packed_count);
    try testing.expectEqual(packed_count, packed_count & fifo.status.tdc_mask);
}

test "a count past the depth saturates rather than wrapping the field" {
    const packed_count = fifo.transmitCount(99);
    try testing.expectEqual(fifo.transmitCount(fifo.depth.stages), packed_count);
}

test "the receive count lands in RDC" {
    try testing.expectEqual(@as(u32, 0x0000_0300), fifo.receiveCount(3));
    try testing.expectEqual(@as(u32, 0), fifo.receiveCount(0));
}

test "an assert of both reset bits is an edge on both" {
    try testing.expectEqual(fifo.reset.both, fifo.asserted(0, fifo.reset.both));
}

test "a reset bit already set is not a fresh edge" {
    try testing.expectEqual(@as(u32, 0), fifo.asserted(fifo.reset.both, fifo.reset.both));
    try testing.expectEqual(
        fifo.reset.transmit,
        fifo.asserted(fifo.reset.receive, fifo.reset.both),
    );
}

test "bits outside the two resets are not an edge" {
    try testing.expectEqual(@as(u32, 0), fifo.asserted(0, 0xFFFF_FFFC));
}

test "clearing a reset bit is not an edge" {
    try testing.expectEqual(@as(u32, 0), fifo.asserted(fifo.reset.both, 0));
}
