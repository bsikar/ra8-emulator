//! CAN-FD: the two controllers, the mode state machine a driver waits on,
//! and the difference between a frame that was transmitted and one that was
//! received.
//!
//! CANFD0 sits at 0x4038_0000 and CANFD1 at 0x4038_2000, each a 0x1920-byte
//! channel window (ra8_canfd_regs.h, FSP R_CANFD_Type). There is no bus and
//! no other node here, so what a headless run can observe is the internal
//! loopback the `canfd_loopback` and `canfd_filter` examples drive: out of
//! reset mode, program the filter, write a frame into TX message buffer 0,
//! assert CFDTMC[0].TMTR, then poll RX FIFO 0 and read the frame back.
//!
//! Ported from board_periph_canfd.c on dev, with five things that model does
//! not do.
//!
//! THE PART COMES UP IN RESET MODE. dev powers every register up at zero, and
//! zero in CFDGSTS reads as operation mode, so an image that never programmed
//! the state machine transmits there and would sit in global reset on
//! silicon. Here both machines power up in reset, which is also what the
//! driver's first poll is waiting to see.
//!
//! A TRANSMIT NEEDS AN OPERATING CHANNEL. dev copies the TX buffer into the
//! receive stage on any TMTR whatever the two mode registers say. Here a
//! request made while either machine is out of operation mode moves nothing:
//! it is refused and counted, so the run says the channel was never started.
//!
//! THE RECEIVE SIDE IS A FIFO. dev keeps one stage and overwrites it, so a
//! second frame delivered before the firmware reads silently replaces the
//! first and the reader never learns it missed one. Here the stages queue,
//! oldest first, and a delivery with no stage free is counted as lost.
//!
//! A POP TAKES A FRAME THAT WAS THERE. dev's CFDRFPCTR write sets RFEMP and
//! drops RFIF whatever the FIFO holds, so a pop with nothing queued reports
//! an empty FIFO the firmware never drained, and the window keeps answering
//! with the frame it last held. Here a pop of an empty FIFO is refused and
//! counted, and the window reads zero once the last frame has been taken.
//!
//! STATUS IS WHAT THE CONTROLLER RAISED. dev drops every store into the flat
//! register array, so firmware can write CFDRFSTS itself and read back a
//! frame that never arrived. Refused and counted here, the SRAMESR / CETCR /
//! INTS pattern, and narrow writes keep the bytes they do not name, which
//! dev's reg[off / 4] = value wipes.
//!
//! AN ERROR FLAG IS THE CONTROLLER'S TO RAISE. CFDCnERFL was not interpreted
//! at all, so it fell into the flat shadow and read back whatever was last
//! written at it. The flags are write-ZERO-to-clear, so a driver that acks
//! them the way most CAN parts want, by writing ones, SET all fifteen here,
//! and the driver's own clear writes the inverse of its mask so the rest
//! survived their own acknowledgement. The dispatch then hands that word to
//! the application as errors that never happened. The rule and its evidence
//! live in src/chip/periph/canfd/error_flags.zig.
//!
//! A MODE WRITE LANDS ON NOTHING WHILE THE MACHINE IS ASLEEP. Neither model
//! knew the sleep request beside the mode field, so a driver that leaves it
//! set reached operation mode here and hangs on silicon. The rule and its
//! evidence live in src/chip/periph/canfd/sleep.zig.
//!
//! KEPT FROM DEV DELIBERATELY: the acceptance filter and its open-when-empty
//! rule, so an image that programs no CFDGAFL entry keeps receiving
//! everything, and a programmed entry drops the identifier it does not match.
//!
//! NOT MODELLED, AND NOT GUESSED: bit timing and the rate registers, the
//! other RX FIFOs and the receive buffers, TX queues and history, error
//! counters and the bus-off machine, and every interrupt besides the
//! RX-FIFO one. The rest of the window is shadowed, and never read.
const std = @import("std");

const errors = @import("error_flags.zig");
pub const fifo = @import("fifo.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");
pub const rx = @import("rx/rx.zig");
pub const sleep = @import("sleep.zig");
pub const tx_status = @import("tx_status.zig");

/// The geometry, the offsets and the field masks, split into
/// regs.zig and reached through the block the way the other parts of
/// it are.
pub const unit0_base = regs.unit0_base;
pub const unit1_base = regs.unit1_base;
pub const win_span = regs.win_span;
pub const unit_count = regs.unit_count;
pub const off_cnctr = regs.off_cnctr;
pub const off_cnsts = regs.off_cnsts;
pub const off_gctr = regs.off_gctr;
pub const off_gsts = regs.off_gsts;
pub const off_rfsts0 = regs.off_rfsts0;
pub const off_rfpctr0 = regs.off_rfpctr0;
pub const off_tmc0 = regs.off_tmc0;
pub const off_tmsts0 = regs.off_tmsts0;
pub const off_afl = regs.off_afl;
pub const off_rf0 = regs.off_rf0;
pub const off_tm0 = regs.off_tm0;
pub const afl = regs.afl;
pub const field = regs.field;
pub const event = regs.event;
pub const Due = regs.Due;
pub const Mode = regs.Mode;

/// The error-flag rule, reached as `canfd.error_flags` the way the other
/// split parts of this block are reached through it.
pub const error_flags = errors;

/// The CFDRFSTS rule, reached the same way.
pub const rx_flags = rx.status;

const part = lanes.part;
const merge = lanes.merge;

const shadow_words: usize = win_span / 4;
const frame_span: u32 = @as(u32, fifo.frame_words) * 4;

/// One controller: the two mode machines, the receive FIFO, and what the run
/// should be told about the traffic it was given.
pub const Unit = struct {
    /// The state machines, both in reset from power-up as on silicon.
    global: Mode = .reset,
    channel: Mode = .reset,
    /// Both sleep requests, set from power-up. See sleep.zig.
    dozing: sleep.Pair = .{},
    /// CFDTMC[0], with TMTR cleared once the frame has gone.
    tmc: u32 = 0,
    /// CFDTMSTS[0], the transmit result. Set by the controller, cleared by
    /// software, and the gate on every later request. See
    /// src/chip/periph/canfd/tx_status.zig.
    tx: tx_status.Status = .{},
    /// CFDCnERFL: the error flags, which only the controller can raise.
    faults: errors.Errors = .{},
    queue: fifo.Fifo = .{},
    shadow: [shadow_words]u32 = @splat(0),
    /// Frames clocked out of the transmit buffer.
    sent: u32 = 0,
    /// Frames the filter accepted and a stage took.
    received: u32 = 0,
    /// Frames transmitted and dropped by the acceptance filter.
    filtered: u32 = 0,
    /// Transmit requests made out of operation mode: nothing left.
    refused: u32 = 0,
    /// Accepted frames with no stage free.
    lost: u32 = 0,
    /// CFDRFSTS[0]'s latched half: RFMLT, and the stores aimed at it. See
    /// src/chip/periph/canfd/rx.status.zig.
    rx_sts: rx.status.Status = .{},
    /// Accepted frames dropped because CFDRFCC.RFE was never set, so there
    /// was no FIFO to queue them in. See src/chip/periph/canfd/rx.config.zig.
    unarmed: u32 = 0,
    /// CFDRFCC[0], the RX FIFO's own configuration.
    rx: rx.config.Config = .{},
    /// Pops of an empty FIFO.
    starved: u32 = 0,
    /// Stores into a status register the controller owns.
    faked: u32 = 0,

    pub fn quiet(self: *const Unit) bool {
        return self.sent == 0 and self.refused == 0 and self.starved == 0 and
            self.faked == 0 and self.unarmed == 0 and self.faults.quiet() and
            self.rx.quiet() and self.tx.quiet() and self.dozing.quiet() and
            self.rx_sts.quiet() and
            self.global == .reset and self.channel == .reset;
    }

    /// Both machines have to be in operation before a frame can go.
    pub fn running(self: *const Unit) bool {
        return self.global == .operation and self.channel == .operation;
    }

    fn globalStatus(self: *const Unit) u32 {
        return switch (self.global) {
            .reset => field.grststs,
            .halt => field.ghltsts,
            .operation => 0,
        };
    }

    fn channelStatus(self: *const Unit) u32 {
        return switch (self.channel) {
            .reset => field.crststs,
            .halt => field.chltsts,
            .operation => 0,
        };
    }

    /// CFDRFSTS: the queue's live state plus whatever RFMLT is still holding.
    fn fifoStatus(self: *const Unit) u32 {
        return self.rx_sts.read(self.queue.empty(), self.queue.full());
    }

    /// Does the programmed filter let this identifier through? An entry is
    /// active once its mask is non-zero, and with no active entry the filter
    /// is open. Carried from dev, including the open-when-empty rule.
    pub fn accepts(self: *const Unit, id: u32) bool {
        var active = false;
        for (0..afl.count) |slot| {
            const entry = off_afl + @as(u32, @intCast(slot)) * afl.stride;
            const mask = self.shadow[entry / 4 + 1] & fifo.id_mask.extended;
            if (mask == 0) continue;
            active = true;
            const wanted = self.shadow[entry / 4] & fifo.id_mask.extended;
            if (id & mask == wanted & mask) return true;
        }
        return !active;
    }

    /// Clock the frame in TX message buffer 0 out and, if the filter takes
    /// it, into the receive FIFO. True when a stage took it, which is the
    /// only case worth an event.
    fn transmit(self: *Unit) bool {
        if (!self.running()) {
            self.refused +%= 1;
            return false;
        }
        // TMTR is only honoured while TMTRF reads 00b. A result the
        // firmware never cleared turns every later request away.
        if (!self.tx.accepts()) return false;
        var frame = fifo.Frame{};
        for (&frame.words, 0..) |*word, index| {
            word.* = self.shadow[off_tm0 / 4 + index];
        }
        // The frame left the buffer whatever the filter decides: the request
        // completes and TMTR drops, as it does when the arbitration is won.
        self.sent +%= 1;
        self.tmc &= ~field.tmtr;
        self.tx.complete();
        if (!self.accepts(frame.id())) {
            self.filtered +%= 1;
            return false;
        }
        // A FIFO the firmware never enabled is not a full FIFO: the frame
        // has nowhere to go at all, so it is dropped rather than lost.
        if (!self.rx.enabled()) {
            self.unarmed +%= 1;
            return false;
        }
        if (!self.queue.push(frame)) {
            self.lost +%= 1;
            // The firmware's only way to find out, and it stands until the
            // firmware lowers it.
            self.rx_sts.lose();
            return false;
        }
        self.received +%= 1;
        return true;
    }

    /// CFDRFPCTR: advance past the frame the window is showing. A pop with
    /// nothing queued is a drain the firmware did not make.
    fn popFrame(self: *Unit) void {
        if (!self.queue.pop()) self.starved +%= 1;
    }

    fn readWord(self: *const Unit, offset: u32) u32 {
        if (offset >= off_rf0 and offset < off_rf0 + frame_span) {
            return self.queue.word((offset - off_rf0) / 4);
        }
        return switch (offset) {
            off_gsts => self.globalStatus() | self.dozing.global.statusBit(),
            off_cnsts => self.channelStatus() | self.dozing.channel.statusBit(),
            off_rfsts0 => self.fifoStatus(),
            rx.config.off_rfcc0 => self.rx.word,
            off_tmc0 => self.tmc,
            off_tmsts0 => self.tx.word,
            errors.off => self.faults.read(),
            // Write-only: the pointer control has nothing behind it.
            off_rfpctr0 => 0,
            else => self.shadow[offset / 4],
        };
    }

    /// Returns true when the frame reached a stage, so the caller can offer
    /// the receive event.
    fn writeWord(self: *Unit, offset: u32, byte: u32, width: u3, value: u32) bool {
        switch (offset) {
            off_gctr => {
                const held = merge(self.shadow[offset / 4], byte, width, value);
                self.shadow[offset / 4] = held;
                if (self.dozing.global.store(held)) self.global = Mode.fromBits(held);
            },
            off_cnctr => {
                const held = merge(self.shadow[offset / 4], byte, width, value);
                self.shadow[offset / 4] = held;
                if (self.dozing.channel.store(held)) self.channel = Mode.fromBits(held);
            },
            off_gsts, off_cnsts => self.faked +%= 1,
            off_rfsts0 => self.rx_sts.store(byte, width, value),
            off_tmsts0 => {
                // Only mailbox 0 is modelled; a store that names none of
                // its byte is a store into a register nothing here owns.
                if (byte == 0) {
                    self.tx.store(merge(self.tx.word, byte, width, value));
                } else {
                    self.faked +%= 1;
                }
            },
            off_tmc0 => {
                self.tmc = merge(self.tmc, byte, width, value);
                if (self.tmc & field.tmtr != 0) return self.transmit();
            },
            errors.off => self.faults.store(byte, width, value),
            off_rfpctr0 => self.popFrame(),
            rx.config.off_rfcc0 => self.rx.store(
                merge(self.rx.word, byte, width, value),
                self.global == .reset,
            ),
            else => {
                const word = offset / 4;
                self.shadow[word] = merge(self.shadow[word], byte, width, value);
            },
        }
        return false;
    }
};

pub const Canfd = struct {
    units: [unit_count]Unit = @splat(Unit{}),
    /// A delivery on CANFD0 waiting for the chunk boundary.
    raised: bool = false,
    /// Events handed to the board's event path.
    wakes: u32 = 0,

    pub fn init() Canfd {
        return .{};
    }

    pub fn quiet(self: *const Canfd) bool {
        if (self.wakes != 0) return false;
        for (&self.units) |*unit| {
            if (!unit.quiet()) return false;
        }
        return true;
    }

    /// The receive event a delivered frame earned, offered once per boundary.
    pub fn dueEvents(self: *Canfd) Due {
        var due = Due{};
        if (!self.raised) return due;
        self.raised = false;
        self.wakes +%= 1;
        due.appendAssumeCapacity(event.can0_rxf);
        return due;
    }

    pub fn read(self: *Canfd, address: u32, width: u3) u32 {
        const index = unitIndex(address) orelse return 0;
        const offset = address - unitBase(index);
        return part(self.units[index].readWord(offset & ~@as(u32, 3)), offset % 4, width);
    }

    pub fn write(self: *Canfd, address: u32, width: u3, value: u32) void {
        const index = unitIndex(address) orelse return;
        const offset = address - unitBase(index);
        const delivered = self.units[index].writeWord(
            offset & ~@as(u32, 3),
            offset % 4,
            width,
            value,
        );
        if (delivered and index == 0) self.raised = true;
    }

    /// One block per controller: the two windows are 0x2000 apart and only
    /// 0x1920 wide, so the gap between them is not ours to answer for.
    pub fn block(self: *Canfd, index: usize) periph.Block {
        return .{
            .name = if (index == 0) "CANFD0" else "CANFD1",
            .base = unitBase(index),
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

/// The base address of one controller, so a test or a later slice does not do
/// the arithmetic itself.
pub fn unitBase(index: usize) u32 {
    return if (index == 0) unit0_base else unit1_base;
}

fn unitIndex(address: u32) ?usize {
    for (0..unit_count) |index| {
        const start = unitBase(index);
        if (address >= start and address - start < win_span) return index;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Canfd = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Canfd = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

// --- tests ---

const chip_self = @This();

const canfd = @This();

const rx_config = chip_self.rx.config;

/// CFDRFCC.RFDC = 001b, the four-message depth ra8_canfd.c programs.
const depth_4: u32 = 1 << 8;

const unit0 = canfd.unit0_base;

const unit1 = canfd.unit1_base;

/// Bring both mode machines of one unit into operation, the way the driver
/// does: global first, then the channel.
fn test_start(model: *canfd.Canfd, base: u32) void {
    // ra8_canfd.c programs the FIFO depth while the global machine is still
    // in reset, brings both machines up, and only then sets RFE, which does
    // not take in GL_RESET. See src/chip/periph/canfd/rx/config.zig.
    model.write(base + rx_config.off_rfcc0, 4, depth_4);
    model.write(base + canfd.off_gctr, 4, 0);
    model.write(base + canfd.off_cnctr, 4, 0);
    model.write(base + rx_config.off_rfcc0, 4, depth_4 | rx_config.field.rfe);
}

/// Load TX message buffer 0 with an identifier, a length code and one data
/// word, then assert the transmit request.
fn send(model: *canfd.Canfd, base: u32, id: u32, dlc: u32, payload: u32) void {
    // ra8_canfd_transmit clears the previous result first: TMTR is only
    // honoured while TMTRF reads 00b. See src/chip/periph/canfd/tx_status.zig.
    model.write(base + canfd.off_tmsts0, 1, 0);
    model.write(base + canfd.off_tm0, 4, id);
    model.write(base + canfd.off_tm0 + 4, 4, dlc << fifo.ptr.dlc_shift);
    model.write(base + canfd.off_tm0 + 12, 4, payload);
    model.write(base + canfd.off_tmc0, 4, canfd.field.tmtr);
}

/// Program acceptance-filter slot `slot` with an identifier and its mask.
fn filter(model: *canfd.Canfd, base: u32, slot: u32, id: u32, mask: u32) void {
    const entry = canfd.off_afl + slot * canfd.afl.stride;
    model.write(base + entry, 4, id);
    model.write(base + entry + 4, 4, mask);
}

test "both machines power up in reset, and the FIFO powers up empty" {
    var model = canfd.Canfd.init();
    // Unit 0 was never started, so it is still asleep beside its reset status.
    try std.testing.expectEqual(
        canfd.field.grststs | chip_self.sleep.status,
        model.read(unit0 + canfd.off_gsts, 4),
    );
    // Power-up: in reset and asleep, the pair the JTAG dump showed.
    try std.testing.expectEqual(
        canfd.field.crststs | chip_self.sleep.status,
        model.read(unit0 + canfd.off_cnsts, 4),
    );
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    // GRAMINIT is clear from power-up: there is no message RAM to initialise.
    const gsts = model.read(unit0 + canfd.off_gsts, 4);
    try std.testing.expectEqual(@as(u32, 0), gsts & canfd.field.graminit);
    try std.testing.expect(model.quiet());
}

test "the mode machines report what was asked of them" {
    var model = canfd.Canfd.init();
    model.write(unit0 + canfd.off_gctr, 4, 2);
    try std.testing.expectEqual(canfd.field.ghltsts, model.read(unit0 + canfd.off_gsts, 4));
    model.write(unit0 + canfd.off_gctr, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_gsts, 4));
    model.write(unit0 + canfd.off_cnctr, 4, 2);
    try std.testing.expectEqual(canfd.field.chltsts, model.read(unit0 + canfd.off_cnsts, 4));
    model.write(unit0 + canfd.off_cnctr, 4, 1);
    // Awake from the halt write above, so the sleep status is down.
    try std.testing.expectEqual(canfd.field.crststs, model.read(unit0 + canfd.off_cnsts, 4));
}

test "a transmit out of operation mode moves nothing" {
    var model = canfd.Canfd.init();
    send(&model, unit0, 0x123, 8, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].refused);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].sent);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    // The channel alone is not enough either.
    model.write(unit0 + canfd.off_gctr, 4, 0);
    model.write(unit0 + canfd.off_cnctr, 4, 2);
    send(&model, unit0, 0x123, 8, 0);
    try std.testing.expectEqual(@as(u32, 2), model.units[0].refused);
}

test "a frame comes back byte for byte once both machines run" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x123, 8, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].received);
    try std.testing.expectEqual(canfd.field.rfif, model.read(unit0 + canfd.off_rfsts0, 4));
    try std.testing.expectEqual(@as(u32, 0x123), model.read(unit0 + canfd.off_rf0, 4));
    const ptr_word = model.read(unit0 + canfd.off_rf0 + 4, 4);
    try std.testing.expectEqual(@as(u32, 8), ptr_word >> fifo.ptr.dlc_shift);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), model.read(unit0 + canfd.off_rf0 + 12, 4));
}

test "the transmit request clears and the buffer reports completion" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x100, 2, 0);
    const tmc = model.read(unit0 + canfd.off_tmc0, 4);
    try std.testing.expectEqual(@as(u32, 0), tmc & canfd.field.tmtr);
    try std.testing.expectEqual(canfd.field.tmtrf_done, model.read(unit0 + canfd.off_tmsts0, 4));
}

test "a pop empties the FIFO and the window stops answering" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x321, 4, 0xA5A5_A5A5);
    model.write(unit0 + canfd.off_rfpctr0, 4, 0xFF);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_rf0, 4));
    try std.testing.expectEqual(@as(u32, 0), model.units[0].starved);
}

test "a pop with nothing queued is refused" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_rfpctr0, 4, 0xFF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].starved);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
}

test "two frames queue, oldest first, instead of overwriting" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x111, 1, 0x1111_1111);
    send(&model, unit0, 0x222, 2, 0x2222_2222);
    try std.testing.expectEqual(@as(u32, 0x111), model.read(unit0 + canfd.off_rf0, 4));
    model.write(unit0 + canfd.off_rfpctr0, 4, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x222), model.read(unit0 + canfd.off_rf0, 4));
    try std.testing.expectEqual(@as(u32, 0x2222_2222), model.read(unit0 + canfd.off_rf0 + 12, 4));
}

test "a delivery with no stage free is counted as lost" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    for (0..fifo.depth) |index| {
        send(&model, unit0, @intCast(index + 1), 0, 0);
    }
    try std.testing.expectEqual(@as(u32, 0), model.units[0].lost);
    send(&model, unit0, 0x7FF, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].lost);
    try std.testing.expectEqual(@as(u32, fifo.depth), model.units[0].received);
    // The frame still left the buffer: five transmits, four received.
    try std.testing.expectEqual(@as(u32, fifo.depth + 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.read(unit0 + canfd.off_rf0, 4));
}

test "a programmed filter drops the identifier it does not match" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    filter(&model, unit0, 0, 0x100, 0x7FF);
    send(&model, unit0, 0x101, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].filtered);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].received);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    send(&model, unit0, 0x100, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].received);
    try std.testing.expectEqual(@as(u32, 0x100), model.read(unit0 + canfd.off_rf0, 4));
}

test "an unprogrammed filter is open, as it is on dev" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x7AB, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].received);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].filtered);
}

test "a store into a status register is refused" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_gsts, 4, canfd.field.ghltsts);
    model.write(unit0 + canfd.off_cnsts, 4, canfd.field.chltsts);
    // CFDTMSTS[1..3] are mailboxes this model does not carry.
    model.write(unit0 + canfd.off_tmsts0 + 1, 1, canfd.field.tmtrf_done);
    try std.testing.expectEqual(@as(u32, 3), model.units[0].faked);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_gsts, 4));
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_tmsts0, 4));
}

test "a store into CFDRFSTS goes to the flag rule rather than the faked count" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    // RFIF is the controller's, so the store is counted as an invented flag
    // by rx_status.zig and the register still reads empty.
    model.write(unit0 + canfd.off_rfsts0, 4, canfd.field.rfif);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].faked);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].rx_sts.invented);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
}

test "a transmit request is dropped while the previous result stands" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    // The first frame goes and leaves TMTRF = 10b behind it.
    model.write(unit0 + canfd.off_tm0, 4, 0x123);
    model.write(unit0 + canfd.off_tmc0, 4, canfd.field.tmtr);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(canfd.field.tmtrf_done, model.read(unit0 + canfd.off_tmsts0, 4));
    // A driver that forgets the clear gets nothing out of the next request,
    // which is what ra8_canfd_transmit's own comment describes.
    model.write(unit0 + canfd.off_tmc0, 4, canfd.field.tmtr);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].tx.stalled);
    // Clearing the byte frees the mailbox again.
    model.write(unit0 + canfd.off_tmsts0, 1, 0);
    model.write(unit0 + canfd.off_tmc0, 4, canfd.field.tmtr);
    try std.testing.expectEqual(@as(u32, 2), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].tx.stalled);
}

test "software cannot set TMTRF, only clear it" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_tmsts0, 1, canfd.field.tmtrf_done);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_tmsts0, 4));
    // And a frame really does still go: the mailbox is idle.
    send(&model, unit0, 0x123, 8, 0xABCD_1234);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
}

test "a narrow write keeps the bytes it does not name" {
    var model = canfd.Canfd.init();
    model.write(unit0 + canfd.off_gctr, 4, 0x5A5A_5A00);
    model.write(unit0 + canfd.off_gctr, 1, 2);
    try std.testing.expectEqual(@as(u32, 0x5A5A_5A02), model.read(unit0 + canfd.off_gctr, 4));
    try std.testing.expectEqual(canfd.field.ghltsts, model.read(unit0 + canfd.off_gsts, 4));
    // And a narrow read names only its own byte.
    try std.testing.expectEqual(@as(u32, 0x5A), model.read(unit0 + canfd.off_gctr + 3, 1));
}

test "a byte store to the transmit request leaves the rest of the byte alone" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_tmc0, 4, 0x0000_0080);
    model.write(unit0 + canfd.off_tmc0, 1, 0x81);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 0x80), model.read(unit0 + canfd.off_tmc0, 4));
}

test "the two controllers keep their own state" {
    var model = canfd.Canfd.init();
    test_start(&model, unit1);
    send(&model, unit1, 0x0AA, 3, 0x0BAD_F00D);
    try std.testing.expectEqual(@as(u32, 1), model.units[1].received);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].received);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    try std.testing.expectEqual(@as(u32, 0x0AA), model.read(unit1 + canfd.off_rf0, 4));
    // Unit 0 was never started, so it is still asleep beside its reset status.
    try std.testing.expectEqual(
        canfd.field.grststs | chip_self.sleep.status,
        model.read(unit0 + canfd.off_gsts, 4),
    );
}

test "only a delivered frame on CANFD0 earns the receive event" {
    var model = canfd.Canfd.init();
    test_start(&model, unit1);
    send(&model, unit1, 0x0AA, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), model.dueEvents().len);
    test_start(&model, unit0);
    filter(&model, unit0, 0, 0x200, 0x7FF);
    send(&model, unit0, 0x201, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), model.dueEvents().len);
    send(&model, unit0, 0x200, 0, 0);
    const due = model.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(canfd.event.can0_rxf, due.constSlice()[0]);
    // Offered once: the line is pending until the firmware clears it.
    try std.testing.expectEqual(@as(usize, 0), model.dueEvents().len);
}

test "the block covers its own window and nothing between them" {
    var model = canfd.Canfd.init();
    const first = model.block(0);
    const second = model.block(1);
    try std.testing.expectEqual(unit0, first.base);
    try std.testing.expectEqual(unit1, second.base);
    try std.testing.expect(first.covers(unit0 + canfd.win_span - 4));
    try std.testing.expect(!first.covers(unit0 + canfd.win_span));
    try std.testing.expect(!second.covers(unit1 - 4));
    try std.testing.expectEqualStrings("CANFD0", first.name);
    try std.testing.expectEqualStrings("CANFD1", second.name);
}

test "an address outside both windows reads zero and writes nothing" {
    var model = canfd.Canfd.init();
    model.write(unit0 + canfd.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.win_span, 4));
    try std.testing.expect(model.quiet());
}

test "a frame the filter took is dropped when the FIFO was never enabled" {
    var model = canfd.Canfd.init();
    // Both machines run, but nothing ever wrote CFDRFCC: the driver skipped
    // internal_enable_rx_fifo0.
    model.write(unit0 + canfd.off_gctr, 4, 0);
    model.write(unit0 + canfd.off_cnctr, 4, 0);
    send(&model, unit0, 0x123, 8, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].unarmed);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].lost);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
}

test "the enable write in GL_RESET is refused and the frame still drops" {
    var model = canfd.Canfd.init();
    // The order ra8_canfd.c warns against: RFE asked for before the global
    // machine leaves reset.
    model.write(unit0 + rx_config.off_rfcc0, 4, depth_4 | rx_config.field.rfe);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].rx.refused);
    model.write(unit0 + canfd.off_gctr, 4, 0);
    model.write(unit0 + canfd.off_cnctr, 4, 0);
    send(&model, unit0, 0x123, 8, 0xC0FF_EE00);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].unarmed);
    // The depth survived the refusal, so the retry the driver makes works.
    model.write(unit0 + rx_config.off_rfcc0, 4, depth_4 | rx_config.field.rfe);
    send(&model, unit0, 0x123, 8, 0xC0FF_EE00);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].unarmed);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_rfsts0, 4) & canfd.field.rfemp);
}

test "CFDRFCC reads back what the firmware left in it" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    try std.testing.expectEqual(
        depth_4 | rx_config.field.rfe,
        model.read(unit0 + rx_config.off_rfcc0, 4),
    );
    // And the second unit is untouched by the first.
    try std.testing.expectEqual(@as(u32, 0), model.read(unit1 + rx_config.off_rfcc0, 4));
}

test {
    _ = errors;
    _ = fifo;
    _ = rx;
    _ = sleep;
    _ = tx_status;
}
