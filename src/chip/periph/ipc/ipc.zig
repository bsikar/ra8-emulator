//! Cross-core IPC mailbox at 0x4002_0000, with four channel windows from
//! +0xC0 at stride 0x20. IPC0 channels 0/1 receive CPU1 -> CPU0; IPC1
//! channels 2/3 receive CPU0 -> CPU1. Events are delivered at chunk boundaries.
//!
//! Each channel has a pending-IRQ byte and a four-word FIFO. TXD/ISET send;
//! STA/RXD/CLR receive and acknowledge. FIFO overflow/underflow latch
//! FERR/RERR and increment the corresponding dropped-access counters.
//! TXD/RXD require word accesses; rejected widths leave the FIFO unchanged.
//!
//! sync.zig owns semaphores and NMI doorbells. A semaphore read returns the
//! prior lock value and claims bit 0 (HUM 3.2.3 p210); accesses that do not
//! name bit 0 cannot claim it. Other bytes below +0xC0 remain shadowed.
//! NMI delivery and interrupts other than the receive events are unmodelled.

const std = @import("std");

pub const attr = @import("attr.zig");
const Bounded = @import("../../core/bounded.zig").Bounded;
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
const prcr = @import("../prcr.zig");
const repeating = @import("repeat.zig");
pub const sync = @import("sync.zig");

/// IPC geometry (ra8_ipc_regs.h). The bus folds the Non-secure alias onto
/// this base before it arrives.
pub const win_base: u32 = 0x4002_0000;
pub const win_span: u32 = 0x140;

/// The channel windows: four of them, 0x20 apart, starting at 0xC0. Below
/// 0xC0 are the semaphores and the NMI windows, which sync.zig owns.
pub const ch0_offset: u32 = 0xC0;
pub const ch_stride: u32 = 0x20;
pub const ch_count: usize = 4;
/// Channels below this are IPC0 (CPU1 -> CPU0); the rest are IPC1.
pub const unit_split: usize = 2;
/// Four stages, the depth the hardware manual fixes.
pub const fifo_depth: usize = 4;

/// The registers this model interprets. Everything else is shadow.
pub const off_sta: u32 = 0x00;
pub const off_iset: u32 = 0x04;
pub const off_txd: u32 = 0x08;
pub const off_rxd: u32 = 0x0C;
pub const off_clr: u32 = 0x10;

pub const field = struct {
    /// STA and CLR: the eight maskable IRQ lines.
    pub const irq: u32 = 0x0000_00FF;
    /// STA.RDY, the receive FIFO holding something.
    pub const rdy: u32 = 0x0001_0000;
    /// STA.FULL, all four stages taken.
    pub const full: u32 = 0x0002_0000;
    /// STA.RERR, a read that found the FIFO empty.
    pub const rerr: u32 = 0x0100_0000;
    /// STA.FERR, a write that found the FIFO full.
    pub const ferr: u32 = 0x0200_0000;
    /// CLR.RST, empty the FIFO.
    pub const rst: u32 = 0x0001_0000;
    /// CLR.RCLR and CLR.FCLR, drop the sticky error latches.
    pub const rclr: u32 = 0x0100_0000;
    pub const fclr: u32 = 0x0200_0000;
};

/// The receive events the two units raise on their own side.
pub const event = struct {
    pub const ipc0_irq: u16 = 0x05B;
    pub const ipc1_irq: u16 = 0x05C;
};

/// One event per boundary: the line is already pending in the controller, so
/// a second raise before the core takes it would be the same line twice.
pub const Due = Bounded(u16, 1);

const shadow_words: usize = win_span / 4;

/// One channel: the pending IRQ lines, the four-stage message FIFO behind
/// them, and what the run should be told about the traffic it carried.
pub const Channel = struct {
    /// The IRQ lines ISET has latched and CLR has not yet dropped.
    pending: u32 = 0,
    /// Ring storage: `rd` is the oldest entry, `count` the fill level.
    word: [fifo_depth]u32 = @splat(0),
    rd: usize = 0,
    count: usize = 0,
    /// The sticky error latches, which only CLR drops.
    rerr: bool = false,
    ferr: bool = false,
    /// ISET stores that latched at least one line.
    sends: u32 = 0,
    /// Words the FIFO took, and words it gave back.
    pushes: u32 = 0,
    pops: u32 = 0,
    /// Words a full FIFO could not take: the message never arrived.
    lost: u32 = 0,
    /// Reads that found the FIFO empty: no message was there to take.
    starved: u32 = 0,
    /// Loads of RXD narrower than a word. Refused, so the stage stays.
    narrow_reads: u32 = 0,
    /// Stores to TXD narrower than a word. Refused, so no part-written
    /// message is pushed.
    narrow_writes: u32 = 0,

    pub fn quiet(self: *const Channel) bool {
        return self.pending == 0 and self.count == 0 and self.sends == 0 and
            self.pushes == 0 and self.pops == 0 and self.lost == 0 and
            self.starved == 0 and self.narrow_reads == 0 and
            self.narrow_writes == 0 and !self.rerr and !self.ferr;
    }

    /// STA is composed, never stored: the FIFO bits follow the ring and the
    /// error bits follow the latches.
    pub fn status(self: *const Channel) u32 {
        var value: u32 = self.pending;
        if (self.count > 0) value |= field.rdy;
        if (self.count >= fifo_depth) value |= field.full;
        if (self.rerr) value |= field.rerr;
        if (self.ferr) value |= field.ferr;
        return value;
    }

    /// Latch the written IRQ lines. Returns whether anything was named, so
    /// the unit knows a store worth an event from one that said nothing.
    fn set(self: *Channel, value: u32) bool {
        const bits = value & field.irq;
        if (bits == 0) return false;
        self.pending |= bits;
        self.sends +%= 1;
        return true;
    }

    /// Push one word. A full FIFO drops it and latches FERR: on silicon the
    /// message is gone, and the run should say how many went that way.
    fn push(self: *Channel, value: u32) void {
        if (self.count >= fifo_depth) {
            self.ferr = true;
            self.lost +%= 1;
            return;
        }
        self.word[(self.rd + self.count) % fifo_depth] = value;
        self.count += 1;
        self.pushes +%= 1;
    }

    /// Pop the oldest word. An empty FIFO latches RERR and hands back zero:
    /// there was no message, and serving the last one again would invent it.
    fn pop(self: *Channel) u32 {
        if (self.count == 0) {
            self.rerr = true;
            self.starved +%= 1;
            return 0;
        }
        const taken = self.word[self.rd];
        self.rd = (self.rd + 1) % fifo_depth;
        self.count -= 1;
        self.pops +%= 1;
        return taken;
    }

    /// CLR is write-one-to-clear over the IRQ lines, plus the FIFO reset and
    /// the two error-latch clears.
    fn clear(self: *Channel, value: u32) void {
        self.pending &= ~(value & field.irq);
        if (value & field.rst != 0) {
            self.rd = 0;
            self.count = 0;
        }
        if (value & field.rclr != 0) self.rerr = false;
        if (value & field.fclr != 0) self.ferr = false;
    }
};

/// The semaphore and NMI half of the block, re-exported so a caller
/// reaches it the way it reaches the channels.
pub const synchro = sync;
pub const attribution = attr;

/// Where an offset in the window lands.
const Slot = struct { index: usize, reg: u32 };

pub const Ipc = struct {
    channels: [ch_count]Channel = @splat(Channel{}),
    /// IPCSEM0..15 and the two NMI doorbells, below the channel windows.
    locks: sync.Sync = .{},
    /// What neither the channels nor the locks own: the gap at 0x040 and
    /// the padding inside each window. Held so a read-modify-write
    /// survives, never interpreted.
    shadow: [shadow_words]u32 = @splat(0),
    /// An IPC0 poke waiting for the chunk boundary to be offered as an event.
    raised: bool = false,
    /// Events handed to the board's event path.
    wakes: u32 = 0,
    /// ISET stores on a channel whose receiving core this build does not run.
    undelivered: u32 = 0,
    /// IPCSAR / IPCPAR, which say whether a channel was given to the
    /// Non-Secure world. They live in CPSCU rather than this window, so
    /// they are a block of their own; they are held here because they
    /// attribute these channels and nothing else.
    attrib: attr.Attribution = .{},

    pub fn init() Ipc {
        return .{};
    }

    /// Hand the attribution pair the protection model, without which it
    /// cannot tell whether PRC4 was open and so accepts nothing.
    pub fn protect(self: *Ipc, protection: *const prcr.Prcr) void {
        self.attrib = attr.Attribution.init(protection);
    }

    /// The CPSCU window that attributes these channels, offered separately
    /// because it is nowhere near this block's base.
    pub fn attributionBlock(self: *Ipc) periph.Block {
        return self.attrib.block();
    }

    pub fn quiet(self: *const Ipc) bool {
        if (self.wakes != 0 or self.undelivered != 0) return false;
        if (!self.attrib.quiet()) return false;
        if (!self.locks.quiet()) return false;
        for (&self.channels) |*unit| {
            if (!unit.quiet()) return false;
        }
        return true;
    }

    /// The receive event a poke earned, offered once per boundary.
    pub fn dueEvents(self: *Ipc) Due {
        var due = Due{};
        if (!self.raised) return due;
        self.raised = false;
        self.wakes +%= 1;
        due.appendAssumeCapacity(event.ipc0_irq);
        return due;
    }

    pub fn read(self: *Ipc, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const byte = offset % 4;
        if (decode(offset)) |slot| {
            const unit = &self.channels[slot.index];
            switch (slot.reg) {
                off_sta => return lanes.part(unit.status(), byte, width),
                // A stage is consumed by the load, so a load that cannot
                // carry a whole one must not make it. The refusal reads
                // back zero, which is what a stage nobody took holds for
                // the caller anyway.
                off_rxd => {
                    if (width < 4) {
                        unit.narrow_reads +%= 1;
                        return 0;
                    }
                    return unit.pop();
                },
                // ISET, TXD and CLR are actions; nothing sits behind them.
                off_iset, off_txd, off_clr => return 0,
                else => {},
            }
        } else if (self.locks.read(offset, lanes.named(byte, width))) |value| {
            return lanes.part(value, byte, width);
        }
        return lanes.part(self.shadow[offset / 4], byte, width);
    }

    pub fn write(self: *Ipc, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const byte = offset % 4;
        if (decode(offset)) |slot| {
            const named = lanes.merge(0, byte, width, value);
            switch (slot.reg) {
                // ISET and CLR name lines, one bit each, so the lanes a
                // narrow store reaches are exactly the lines it asks for.
                off_iset => self.poke(slot.index, named),
                // A message is a word, not lines: the lanes this store did
                // not name hold nothing to push with it.
                off_txd => {
                    if (width < 4) {
                        self.channels[slot.index].narrow_writes +%= 1;
                        return;
                    }
                    self.channels[slot.index].push(value);
                },
                off_clr => self.channels[slot.index].clear(named),
                // Status, and a status register does not take a store.
                off_sta, off_rxd => {},
                else => self.shadowWrite(offset, byte, width, value),
            }
            return;
        }
        if (self.locks.write(offset, lanes.merge(0, byte, width, value))) return;
        self.shadowWrite(offset, byte, width, value);
    }

    /// Latch the lines, then decide who the poke was for. Only the unit whose
    /// receiver is the core this build runs raises anything.
    fn poke(self: *Ipc, index: usize, value: u32) void {
        if (!self.channels[index].set(value)) return;
        if (index < unit_split) {
            self.raised = true;
        } else {
            self.undelivered +%= 1;
        }
    }

    fn shadowWrite(self: *Ipc, offset: u32, byte: u32, width: u3, value: u32) void {
        const word = offset / 4;
        self.shadow[word] = lanes.merge(self.shadow[word], byte, width, value);
    }

    pub fn block(self: *Ipc) periph.Block {
        return .{
            .name = "IPC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .repeatFn = repeatThunk,
        };
    }
};

/// Which channel an offset belongs to, and which register inside it. Null
/// for the semaphore and NMI region below the first window.
fn decode(offset: u32) ?Slot {
    if (offset < ch0_offset) return null;
    const relative = offset - ch0_offset;
    const index = relative / ch_stride;
    if (index >= ch_count) return null;
    return .{ .index = index, .reg = (relative % ch_stride) & ~@as(u32, 3) };
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Ipc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn repeatThunk(context: *anyopaque, address: u32, width: u3, times: u64) bool {
    const self: *Ipc = @ptrCast(@alignCast(context));
    return repeating.repeat(self, address -% win_base, width, times);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Ipc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The base address of one channel window, so a test or a later slice does
/// not do the arithmetic itself.
pub fn channelAddress(index: usize) u32 {
    return win_base + ch0_offset + @as(u32, @intCast(index)) * ch_stride;
}

const ipc = @This();

fn test_unit() ipc.Ipc {
    return ipc.Ipc.init();
}

fn test_reg(channel: usize, offset: u32) u32 {
    return ipc.channelAddress(channel) + offset;
}

test "a fresh unit is quiet and every channel reads idle" {
    var mailbox = test_unit();
    try std.testing.expect(mailbox.quiet());
    for (0..ipc.ch_count) |channel| {
        try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(channel, ipc.off_sta), 4));
    }
}

test "an ISET store latches the lines it names and STA shows them" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_iset), 4, 0x05);
    try std.testing.expectEqual(@as(u32, 0x05), mailbox.read(test_reg(0, ipc.off_sta), 4));
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[0].sends);
}

test "bits above the eight IRQ lines are not lines and latch nothing" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_iset), 4, 0xFF00);
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_sta), 4));
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[0].sends);
    try std.testing.expect(!mailbox.raised);
}

test "an IPC0 poke raises the receive event once at the boundary" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_iset), 4, 0x01);
    const due = mailbox.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(ipc.event.ipc0_irq, due.constSlice()[0]);
    // The line is pending in the controller now; a second boundary with no
    // new poke offers nothing.
    try std.testing.expectEqual(@as(usize, 0), mailbox.dueEvents().len);
    try std.testing.expectEqual(@as(u32, 1), mailbox.wakes);
}

test "an IPC1 poke is addressed to a core this build does not run" {
    var mailbox = test_unit();
    mailbox.write(test_reg(2, ipc.off_iset), 4, 0x02);
    // dev raises IRQ1 on whichever engine stored, which is the sender.
    try std.testing.expectEqual(@as(usize, 0), mailbox.dueEvents().len);
    try std.testing.expectEqual(@as(u32, 1), mailbox.undelivered);
    // The line is still latched: the message is there if the other core runs.
    try std.testing.expectEqual(@as(u32, 0x02), mailbox.read(test_reg(2, ipc.off_sta), 4));
}

test "CLR is write-one-to-clear over the pending lines" {
    var mailbox = test_unit();
    mailbox.write(test_reg(1, ipc.off_iset), 4, 0x0F);
    mailbox.write(test_reg(1, ipc.off_clr), 4, 0x09);
    try std.testing.expectEqual(@as(u32, 0x06), mailbox.read(test_reg(1, ipc.off_sta), 4));
}

test "a pushed word comes back once, in the order it was sent" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_txd), 4, 0xA1B2C3D4);
    mailbox.write(test_reg(0, ipc.off_txd), 4, 0x11223344);
    try std.testing.expectEqual(ipc.field.rdy, mailbox.read(test_reg(0, ipc.off_sta), 4) & ipc.field.rdy);
    try std.testing.expectEqual(@as(u32, 0xA1B2C3D4), mailbox.read(test_reg(0, ipc.off_rxd), 4));
    try std.testing.expectEqual(@as(u32, 0x11223344), mailbox.read(test_reg(0, ipc.off_rxd), 4));
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_sta), 4) & ipc.field.rdy);
}

test "the FIFO is four stages and FULL says so" {
    var mailbox = test_unit();
    for (0..ipc.fifo_depth) |i| {
        mailbox.write(test_reg(0, ipc.off_txd), 4, @intCast(i + 1));
    }
    const status = mailbox.read(test_reg(0, ipc.off_sta), 4);
    try std.testing.expectEqual(ipc.field.full, status & ipc.field.full);
    try std.testing.expectEqual(@as(u32, 4), mailbox.channels[0].pushes);
}

test "a word a full FIFO could not take is lost, latched and counted" {
    var mailbox = test_unit();
    for (0..ipc.fifo_depth + 2) |i| {
        mailbox.write(test_reg(0, ipc.off_txd), 4, @intCast(i + 1));
    }
    try std.testing.expectEqual(@as(u32, 2), mailbox.channels[0].lost);
    try std.testing.expectEqual(ipc.field.ferr, mailbox.read(test_reg(0, ipc.off_sta), 4) & ipc.field.ferr);
    // The stages hold the first four, not the last four.
    try std.testing.expectEqual(@as(u32, 1), mailbox.read(test_reg(0, ipc.off_rxd), 4));
}

test "a read of an empty FIFO is a message that never arrived" {
    var mailbox = test_unit();
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_rxd), 4));
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[0].starved);
    try std.testing.expectEqual(ipc.field.rerr, mailbox.read(test_reg(0, ipc.off_sta), 4) & ipc.field.rerr);
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[0].pops);
}

test "RCLR and FCLR drop the sticky latches, and only those" {
    var mailbox = test_unit();
    _ = mailbox.read(test_reg(0, ipc.off_rxd), 4);
    for (0..ipc.fifo_depth + 1) |i| {
        mailbox.write(test_reg(0, ipc.off_txd), 4, @intCast(i + 1));
    }
    mailbox.write(test_reg(0, ipc.off_clr), 4, ipc.field.rclr);
    var status = mailbox.read(test_reg(0, ipc.off_sta), 4);
    try std.testing.expectEqual(@as(u32, 0), status & ipc.field.rerr);
    try std.testing.expectEqual(ipc.field.ferr, status & ipc.field.ferr);
    mailbox.write(test_reg(0, ipc.off_clr), 4, ipc.field.fclr);
    status = mailbox.read(test_reg(0, ipc.off_sta), 4);
    try std.testing.expectEqual(@as(u32, 0), status & ipc.field.ferr);
}

test "RST empties the FIFO and drops RDY with it" {
    var mailbox = test_unit();
    mailbox.write(test_reg(3, ipc.off_txd), 4, 0xDEAD);
    mailbox.write(test_reg(3, ipc.off_txd), 4, 0xBEEF);
    mailbox.write(test_reg(3, ipc.off_clr), 4, ipc.field.rst);
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(3, ipc.off_sta), 4) & ipc.field.rdy);
    // And the next read finds nothing rather than the dropped words.
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(3, ipc.off_rxd), 4));
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[3].starved);
}

test "channels do not share a FIFO or a pending byte" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_txd), 4, 0x1111);
    mailbox.write(test_reg(0, ipc.off_iset), 4, 0x01);
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(1, ipc.off_sta), 4));
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[1].pushes);
}

test "the semaphore region is a lock now, not a shadow word" {
    var mailbox = test_unit();
    // dev answers 0 here and drops the store, so a claim never reads back.
    // Here the read itself takes IPCSEM4, so the next one is told it lost.
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(ipc.win_base + 0x10, 4));
    try std.testing.expectEqual(@as(u32, 0x0000_0001), mailbox.read(ipc.win_base + 0x10, 4));
    try std.testing.expect(!mailbox.quiet());
}

test "a narrow store to the shadow keeps the bytes it does not name" {
    // 0x40 is the gap between the semaphore file and the NMI windows, one of
    // the stretches below the channels that nothing interprets.
    var mailbox = test_unit();
    mailbox.write(ipc.win_base + 0x40, 4, 0x5A5A_5A5A);
    mailbox.write(ipc.win_base + 0x40, 1, 0xC3);
    try std.testing.expectEqual(@as(u32, 0x5A5A_5AC3), mailbox.read(ipc.win_base + 0x40, 4));
    try std.testing.expectEqual(@as(u32, 0x5A), mailbox.read(ipc.win_base + 0x43, 1));
}

test "a byte store to the top of ISET names no line" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_iset) + 1, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_sta), 4));
    try std.testing.expect(!mailbox.raised);
}

test "an action register reads back nothing, a status register takes no store" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_iset), 4, 0x01);
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_iset), 4));
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_clr), 4));
    mailbox.write(test_reg(0, ipc.off_sta), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x01), mailbox.read(test_reg(0, ipc.off_sta), 4));
}

test "a narrow read of STA names the byte it asked for" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_txd), 4, 0x7777);
    try std.testing.expectEqual(@as(u32, 0x01), mailbox.read(test_reg(0, ipc.off_sta) + 2, 1));
}

test "a halfword load of RXD is refused and the stage stays where it was" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_txd), 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_rxd), 2));
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[0].narrow_reads);
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[0].pops);
    // The message is still there, whole, for the load that can carry it.
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), mailbox.read(test_reg(0, ipc.off_rxd), 4));
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[0].pops);
}

test "a byte load of RXD neither drains a stage nor latches RERR" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_txd), 4, 0x1122_3344);
    _ = mailbox.read(test_reg(0, ipc.off_rxd), 1);
    _ = mailbox.read(test_reg(0, ipc.off_rxd) + 2, 1);
    try std.testing.expectEqual(@as(u32, 2), mailbox.channels[0].narrow_reads);
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[0].starved);
    try std.testing.expect(!mailbox.channels[0].rerr);
    try std.testing.expectEqual(@as(u32, ipc.field.rdy), mailbox.read(test_reg(0, ipc.off_sta), 4));
}

test "a narrow store to TXD pushes nothing rather than a part-written message" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_txd), 2, 0xBEEF);
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[0].narrow_writes);
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[0].pushes);
    try std.testing.expectEqual(@as(u32, 0), mailbox.read(test_reg(0, ipc.off_sta), 4));
}

test "a word store to TXD still carries the whole message" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_txd), 4, 0xA5A5_5A5A);
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[0].narrow_writes);
    try std.testing.expectEqual(@as(u32, 0xA5A5_5A5A), mailbox.read(test_reg(0, ipc.off_rxd), 4));
}

test "ISET and CLR still take a narrow store on the lanes it names" {
    var mailbox = test_unit();
    mailbox.write(test_reg(0, ipc.off_iset), 1, 0x03);
    try std.testing.expectEqual(@as(u32, 0x03), mailbox.read(test_reg(0, ipc.off_sta), 4));
    mailbox.write(test_reg(0, ipc.off_clr), 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x02), mailbox.read(test_reg(0, ipc.off_sta), 4));
    try std.testing.expectEqual(@as(u32, 0), mailbox.channels[0].narrow_writes);
}

test "a refused narrow access leaves the channel quiet on neither counter" {
    var mailbox = test_unit();
    _ = mailbox.read(test_reg(1, ipc.off_rxd), 2);
    mailbox.write(test_reg(1, ipc.off_txd), 1, 0x11);
    try std.testing.expect(!mailbox.channels[1].quiet());
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[1].narrow_reads);
    try std.testing.expectEqual(@as(u32, 1), mailbox.channels[1].narrow_writes);
}

test {
    _ = attr;
    _ = repeating;
    _ = sync;
}
