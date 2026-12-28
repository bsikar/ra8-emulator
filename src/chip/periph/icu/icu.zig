//! The ICU event-link table: how a peripheral event becomes an NVIC line.
//!
//!   IELSR[0..95] (+0x6300, 32-bit each, one per NVIC line)
//!     IELS[9:0]  the event this line listens for, 0 = unlinked
//!     IR    [16] the latched interrupt status flag, WRITE ZERO to clear
//!     DTCE  [24] DTC activation: the slot hands its event to the DTC
const std = @import("std");

const irq_source = @import("../irq_source.zig");

const chip_root = @import("../../root.zig");

pub const irqcr = @import("irqcr.zig");
const lanes = @import("../lanes.zig");
const memmap = @import("../../core/memmap.zig");
const periph = @import("../registry.zig");
pub const source = @import("source.zig");

/// Host-driven pin edges and the ISEL/IRQMD test they pass (RA8EMU-375).
pub const pin_irq = @import("pin_irq.zig");

/// INTSELR: which core each event interrupts (src/chip/periph/icu/intsel.zig).
pub const intsel = @import("intsel.zig");

/// NMIER, NMICLR, NMISR and WUPEN0/1 (src/chip/periph/icu/nmi.zig).
pub const nmi = @import("nmi.zig");

/// R_ICU geometry (ra8_hal/regs/icu.zig): the block is at 0x4000_6000 and the
/// event-link table sits 0x6300 into it.
pub const icu_base: u32 = 0x4000_6000;
const off_ielsr: u32 = 0x6300;
pub const slots: usize = 96;
pub const win_base: u32 = icu_base + off_ielsr;
pub const win_span: u32 = @intCast(slots * 4);

/// IELSR fields (HUM Ch 14.2.17 p 547).
pub const field = struct {
    /// IELS[9:0]: the event number this line listens for. Zero is no link.
    pub const iels: u32 = 0x0000_03FF;
    /// IR[16]: the latched status flag. Cleared by writing ZERO, not one.
    pub const ir: u32 = 0x0001_0000;
    /// DTCE[24]: DTC activation enable. src/chip/periph/dtc/dtc.zig reads it.
    pub const dtce: u32 = 0x0100_0000;
    /// Every bit the register occupies. The rest of the word is reserved: it
    /// reads zero and a store into it is kept nowhere.
    pub const occupied: u32 = iels | ir | dtce;
};

/// The event-link table and the counters behind the end-of-run line.
pub const Icu = struct {
    links: [slots]u32 = @splat(0),
    /// Events raised by a block that some slot was listening for.
    raised: u64 = 0,
    /// Events raised that no slot listens for. Silicon drops these too; they
    /// are counted because an unrouted event is almost always a firmware bug.
    unlinked: u64 = 0,
    /// NVIC lines pended from a fresh event.
    pends: u64 = 0,
    /// NVIC lines pended again because IR was still latched at a boundary.
    repends: u64 = 0,
    /// IRQCRa/IRQCRb, the external-IRQ pins' own control bytes. They live
    /// here rather than on the board because the rule the manual puts on
    /// them is a question about this table: a pin may only be rewritten
    /// while nothing routes its event.
    pins: irqcr.Irqcr = .{},
    /// INTSELR, which core each event interrupts. Held here because the
    /// router that will read it is this table's raise.
    select: intsel.Intsel = .{},
    nmi: nmi.Nmi = .{},
    /// ICU1's event-link table. ICU0 and ICU1 share one address and each
    /// core reaches only its own (HUM Rev 1.30 14.2, p 526), so a bus access
    /// from CPU1 lands here and one from CPU0 lands in `links`. Nothing
    /// raises into this table yet.
    cpu1: [slots]u32 = @splat(0),
    /// Whose access the bus is serving, pointed at the board's bus. Null
    /// leaves every access on ICU0, which is what a single-core run and the
    /// unit tests want.
    issuer: ?*const periph.Issuer = null,

    pub fn init() Icu {
        return .{};
    }

    /// An untouched unit stays out of the end-of-run report.
    pub fn quiet(self: *const Icu) bool {
        return self.raised == 0 and self.unlinked == 0;
    }

    /// The slot listening for `event`, or null. One slot owns a given event,
    /// so the first match wins, the same rule dev's scan uses. IELS = 0 means
    /// the slot is unlinked, so event zero never matches anything.
    fn slotFor(self: *const Icu, event: u16) ?usize {
        return slotIn(&self.links, event);
    }

    /// The slot that activates the DTC for `event`: one linked to it with
    /// DTCE set. A slot can link the same event with DTCE clear, which is an
    /// ordinary CPU interrupt and none of the controller's business, so this
    /// keeps scanning rather than filtering slotFor's answer after the fact.
    pub fn dtcSlotFor(self: *const Icu, event: u16) ?usize {
        return dtcSlotIn(&self.links, event);
    }

    /// The same, in the table of the core `issuer` names.
    pub fn dtcSlotOn(self: *Icu, issuer: periph.Issuer, event: u16) ?usize {
        return dtcSlotIn(self.tableFor(issuer), event);
    }

    fn dtcSlotIn(table: *const [slots]u32, event: u16) ?usize {
        if (event == 0) return null;
        for (table.*, 0..) |link, index| {
            if (link & field.iels != event) continue;
            if (link & field.dtce != 0) return index;
        }
        return null;
    }

    /// Take a slot's DTCE down. The controller does this when a descriptor
    /// runs out (HUM Ch 18 Figure 18.5 p 801), so the next time that event
    /// fires the CPU takes the interrupt instead of the DTC moving nothing.
    pub fn clearDtceOn(self: *Icu, issuer: periph.Issuer, slot: usize) void {
        self.tableFor(issuer)[slot] &= ~field.dtce;
    }

    /// Clear a slot's latched IR flag when the DTC absorbs a non-final
    /// transfer with MRB.DISEL clear (HUM Ch 18.3, Figure 18.5).
    pub fn clearIrOn(self: *Icu, issuer: periph.Issuer, slot: usize) void {
        self.tableFor(issuer)[slot] &= ~field.ir;
    }

    pub fn latched(self: *const Icu, slot: usize) bool {
        return self.links[slot] & field.ir != 0;
    }

    /// A peripheral event fired: latch IR on the slot linked to it and pend
    /// that NVIC line. IR is a flag rather than a count, so an event raised
    /// again while the flag is still up latches nothing new.
    pub fn raise(self: *Icu, core: anytype, event: u16) !void {
        return self.raiseOn(.cpu0, core, event);
    }

    /// The same, on the ICU of the core `issuer` names, pending `core`,
    /// which must be that core: ICU1's lines are CPU1's NVIC inputs.
    fn raiseOn(self: *Icu, issuer: periph.Issuer, core: anytype, event: u16) !void {
        const table = self.tableFor(issuer);
        const slot = slotIn(table, event) orelse {
            self.unlinked += 1;
            return;
        };
        self.raised += 1;
        if (table[slot] & field.ir != 0) return;
        table[slot] |= field.ir;
        try pend(core, slot);
        self.pends += 1;
    }

    /// Re-pend every line whose IR is still latched. The NVIC input is level
    /// driven from IR (HUM Ch 14.2.17), so a handler that returns without
    /// clearing the flag is entered again immediately. Call it at the chunk
    /// boundary, before the controller picks.
    pub fn repend(self: *Icu, core: anytype) !void {
        return self.rependOn(.cpu0, core);
    }

    /// The same, for the ICU of the core `issuer` names.
    fn rependOn(self: *Icu, issuer: periph.Issuer, core: anytype) !void {
        for (self.tableFor(issuer).*, 0..) |link, slot| {
            if (link & field.ir == 0) continue;
            if (try isPending(core, slot)) continue;
            try pend(core, slot);
            self.repends += 1;
        }
    }

    /// Take every latched IR down without touching the links. A system reset
    /// clears IELSR outright on silicon; this tree keeps peripheral state
    /// across a reboot, so clearing the flags is the part that matters: a line
    /// still latched would be re-pended into a firmware that has not put its
    /// vector table back yet.
    pub fn clearLatches(self: *Icu) void {
        for (&self.links) |*link| {
            link.* &= ~field.ir;
        }
        for (&self.cpu1) |*link| {
            link.* &= ~field.ir;
        }
    }

    /// A read is served from the IELSR word the access lands in and then cut
    /// to the byte lanes the width names, so a byte poll of the flag at +2
    /// answers IR rather than the bottom of the event number.
    pub fn read(self: *Icu, address: u32, width: u3) u32 {
        return readTable(&self.links, address, width);
    }

    /// The table the core in front of the bus reaches.
    pub fn tableFor(self: *Icu, issuer: periph.Issuer) *[slots]u32 {
        return switch (issuer) {
            .cpu0 => &self.links,
            .cpu1 => &self.cpu1,
        };
    }

    fn current(self: *Icu) *[slots]u32 {
        const issuer = self.issuer orelse return &self.links;
        return self.tableFor(issuer.*);
    }

    /// IR is WRITE-ZERO-to-clear: a written 0 takes the latched flag down and
    /// a written 1 leaves it standing. Every other bit takes the written
    /// value (active-low/high polarity per HUM): a driver
    /// that ORs a 1 into IR to "clear" it clears nothing on silicon, and the
    /// re-pend above then re-enters the handler forever, which is the storm
    /// the bench hit while the emulator ran the same image clean.
    /// A narrow store is merged into the word first, so the lanes it does not
    /// name keep what they had: the byte store at +2 that takes IR down is
    /// the way a bitfield write reaches this register, and it must not carry
    /// away the event number sitting in the bytes below it.
    pub fn write(self: *Icu, address: u32, width: u3, value: u32) void {
        writeTable(&self.links, address, width, value);
    }

    pub fn block(self: *Icu) periph.Block {
        return self.blockSlots(slots);
    }

    /// Expose the first `slot_count` `IELSR` slots (RA8E1 provides 96: `IELSR0..95`).
    pub fn blockSlots(self: *Icu, slot_count: u32) periph.Block {
        const capped: u32 = @min(slot_count, @as(u32, slots));
        return .{
            .name = "ICU event links",
            .base = win_base,
            .size = capped * 4,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    /// Whether some line is listening for this IRQ channel's event right
    /// now. The pin file cannot answer this; only the table can.
    pub fn pinRouted(self: *const Icu, channel: usize) bool {
        return self.slotFor(irqcr.eventFor(channel)) != null;
    }

    /// The IRQCRa/IRQCRb window. A store is handed the live routed answer,
    /// so unrouting the event before reconfiguring the pin is quiet.
    /// INTSELR and the NMI/wake-up words: the ICU windows outside IELSR.
    pub fn sideBlocks(self: *Icu) [2]periph.Block {
        return .{ self.select.block(), self.nmi.block() };
    }

    /// The NMI/wake-up block alone, for single-core parts without `INTSELR`.
    pub fn nmiBlock(self: *Icu) periph.Block {
        return self.nmi.block();
    }

    pub fn pinsBlock(self: *Icu) periph.Block {
        return .{
            .name = "ICU IRQ pins",
            .base = icu_base,
            .size = irqcr.win_span,
            .context = self,
            .readFn = pinsReadThunk,
            .writeFn = pinsWriteThunk,
        };
    }

    /// RA8E1 `IRQCR0..IRQCR15` (`+0x00..+0x0F`) and `NMICR` (`+0x10`, `R01UH1129EJ0110` section 13.2).
    pub fn pinsBlockRa8e1(self: *Icu) periph.Block {
        return .{
            .name = "ICU IRQ pins",
            .base = icu_base,
            .size = irqcr.off_nmicr + 1,
            .context = self,
            .readFn = pinsReadThunk,
            .writeFn = pinsWriteThunk,
        };
    }

    /// Vendor-neutral `IrqSource` view over CPU0's event-link table.
    pub fn irqSource(self: *Icu) irq_source.IrqSource {
        return source.forIssuer(self, .cpu0);
    }

    /// Vendor-neutral `IrqSource` view over the event-link table of `issuer`.
    pub fn irqSourceFor(self: *Icu, issuer: periph.Issuer) irq_source.IrqSource {
        return source.forIssuer(self, issuer);
    }
};

/// The address of one IELSR slot, so a test or a later slice does not have to
/// do the arithmetic itself.
pub fn slotAddress(slot: usize) u32 {
    return win_base + 4 * @as(u32, @intCast(slot));
}

/// The exception number an ICU line vectors through. Slot n is IRQn, and the
/// architecture numbers IRQ0 as exception 16.
pub fn exceptionFor(slot: usize) u16 {
    return @intCast(16 + slot);
}

fn slotAt(address: u32) ?usize {
    if (address < win_base or address >= win_base + win_span) return null;
    return (address - win_base) / 4;
}

/// Pend an ICU line in the NVIC. The PPB is plain RAM in this emulator, so the
/// ICU sets the ISPR bit and src/chip/periph/nvic/nvic.zig picks it up at the same chunk
/// boundary.
///
/// The pend is unconditional, which is the one place this diverges from dev.
/// dev keeps its own ISER shadow and drops the pend when the line is disabled,
/// so an event that arrives a moment before the firmware enables its line is
/// lost for good. Here IR stays latched and the NVIC masks ISPR with ISER when
/// it picks, so enabling the line afterwards takes the interrupt, which is what
/// a level-driven IR does on silicon.
fn pend(core: anytype, slot: usize) !void {
    const address = pendingWord(slot);
    try core.writeWord(address, (try core.readWord(address)) | pendingBit(slot));
}

fn isPending(core: anytype, slot: usize) !bool {
    return (try core.readWord(pendingWord(slot))) & pendingBit(slot) != 0;
}

fn pendingWord(slot: usize) u32 {
    return memmap.nvic.ispr + 4 * (@as(u32, @intCast(slot)) / 32);
}

fn pendingBit(slot: usize) u32 {
    return @as(u32, 1) << @intCast(slot % 32);
}

/// The slot of `table` listening for `event`, or null. Event zero is no
/// link, so it never matches.
pub fn slotIn(table: *const [slots]u32, event: u16) ?usize {
    if (event == 0) return null;
    for (table, 0..) |link, index| {
        if (link & field.iels == event) return index;
    }
    return null;
}

fn readTable(table: *const [slots]u32, address: u32, width: u3) u32 {
    const slot = slotAt(address) orelse return 0;
    const word = table[slot] & field.occupied;
    return lanes.part(word, lanes.lane(address - win_base), width);
}

fn writeTable(table: *[slots]u32, address: u32, width: u3, value: u32) void {
    const slot = slotAt(address) orelse return;
    const was = table[slot];
    const next = lanes.merge(was, lanes.lane(address - win_base), width, value) & field.occupied;
    const keep: u32 = if (next & field.ir != 0) was & field.ir else 0;
    table[slot] = (next & ~field.ir) | keep;
}

/// The bus window picks the table by whose access it is serving.
fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Icu = @ptrCast(@alignCast(context));
    return readTable(self.current(), address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Icu = @ptrCast(@alignCast(context));
    writeTable(self.current(), address, width, value);
}

fn pinsReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Icu = @ptrCast(@alignCast(context));
    const first = address -% icu_base;
    const span: u32 = @min(width, 4);
    var out: u32 = 0;
    var step: u32 = 0;
    while (step < span) : (step += 1) {
        out |= @as(u32, self.pins.read(first +% step)) << @intCast(step * 8);
    }
    return out;
}

/// A wide store at the top of the window reaches several pins, and each of
/// them gets its own routed answer, because the rule is per channel.
fn pinsWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Icu = @ptrCast(@alignCast(context));
    const first = address -% icu_base;
    var step: u32 = 0;
    while (step < width) : (step += 1) {
        const offset = first + step;
        const byte: u8 = @truncate(value >> @intCast(step * 8));
        if (offset == irqcr.off_nmicr) {
            self.pins.storeNmicr(byte);
            continue;
        }
        const channel = irqcr.channelAt(offset) orelse continue;
        self.pins.store(offset, byte, self.pinRouted(channel));
    }
}

test "an event pends the line whose IELSR listens for it" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(35), 4, 0x123);
    try unit.raise(&core, 0x123);

    try std.testing.expect(unit.latched(35));
    try std.testing.expectEqual(@as(u32, 1) << 3, try pendingBits(&core, 1));
    try std.testing.expectEqual(@as(u64, 1), unit.raised);
    try std.testing.expectEqual(@as(u64, 1), unit.pends);
}

test "an event no slot links is counted and dropped" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(35), 4, 0x123);
    try unit.raise(&core, 0x124);

    try std.testing.expectEqual(@as(u64, 1), unit.unlinked);
    try std.testing.expectEqual(@as(u64, 0), unit.pends);
    try std.testing.expectEqual(@as(u32, 0), try pendingBits(&core, 1));
}

test "IELS zero is no link, so event zero matches nothing" {
    var unit = icu.Icu.init();
    try std.testing.expectEqual(@as(?usize, null), unit.slotFor(0));
    unit.write(icu.slotAddress(7), 4, 0);
    try std.testing.expectEqual(@as(?usize, null), unit.slotFor(0));
}

test "the first slot listening for an event owns it" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(9), 4, 0x122);
    unit.write(icu.slotAddress(40), 4, 0x122);
    try unit.raise(&core, 0x122);

    try std.testing.expect(unit.latched(9));
    try std.testing.expect(!unit.latched(40));
}

test "IR is write-zero-to-clear, so a written one leaves it standing" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(2), 4, 0x123);
    try unit.raise(&core, 0x123);
    try std.testing.expect(unit.latched(2));

    // The move a driver makes when it thinks IR is write-one-to-clear.
    unit.write(icu.slotAddress(2), 4, 0x123 | icu.field.ir);
    try std.testing.expect(unit.latched(2));

    unit.write(icu.slotAddress(2), 4, 0x123);
    try std.testing.expect(!unit.latched(2));
}

test "a write keeps the link and the DTC enable, whatever IR does" {
    var unit = icu.Icu.init();
    unit.write(icu.slotAddress(11), 4, 0x080 | icu.field.dtce);
    const value = unit.read(icu.slotAddress(11), 4);
    try std.testing.expectEqual(@as(u32, 0x080), value & icu.field.iels);
    try std.testing.expect(value & icu.field.dtce != 0);
}

test "a still-latched line is pended again at the boundary" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(1), 4, 0x123);
    try unit.raise(&core, 0x123);
    // Entry clears ISPR, the way src/chip/periph/nvic/nvic.zig does when it vectors in.
    try core.writeWord(test_memmap.nvic.ispr, 0);

    try unit.repend(&core);
    try std.testing.expectEqual(@as(u32, 1) << 1, try pendingBits(&core, 0));
    try std.testing.expectEqual(@as(u64, 1), unit.repends);
}

test "a handler that clears IR is not re-entered" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(1), 4, 0x123);
    try unit.raise(&core, 0x123);
    try core.writeWord(test_memmap.nvic.ispr, 0);
    unit.write(icu.slotAddress(1), 4, 0x123);

    try unit.repend(&core);
    try std.testing.expectEqual(@as(u32, 0), try pendingBits(&core, 0));
    try std.testing.expectEqual(@as(u64, 0), unit.repends);
}

test "a line already pending is not pended twice" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(1), 4, 0x123);
    try unit.raise(&core, 0x123);
    try unit.repend(&core);
    try std.testing.expectEqual(@as(u64, 0), unit.repends);
}

test "an event raised while IR is up latches nothing new" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    unit.write(icu.slotAddress(5), 4, 0x123);
    try unit.raise(&core, 0x123);
    try unit.raise(&core, 0x123);

    try std.testing.expectEqual(@as(u64, 2), unit.raised);
    try std.testing.expectEqual(@as(u64, 1), unit.pends);
}

test "the pend is unconditional, so a line enabled later still takes it" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();

    // Nothing has written ISER: dev would drop this pend and lose the event.
    unit.write(icu.slotAddress(64), 4, 0x122);
    try unit.raise(&core, 0x122);
    try std.testing.expectEqual(@as(u32, 1), try pendingBits(&core, 2));
}

test "an address outside the table answers nothing and changes nothing" {
    var unit = icu.Icu.init();
    unit.write(icu.win_base + icu.win_span, 4, 0x123);
    try std.testing.expectEqual(@as(u32, 0), unit.read(icu.win_base + icu.win_span, 4));
    try std.testing.expectEqual(@as(?usize, null), unit.slotFor(0x123));
    try std.testing.expect(unit.quiet());
}

test "slot n vectors through exception 16 + n" {
    try std.testing.expectEqual(@as(u16, 16), icu.exceptionFor(0));
    try std.testing.expectEqual(@as(u16, 51), icu.exceptionFor(35));
    try std.testing.expectEqual(icu.win_base + 4 * 35, icu.slotAddress(35));
}

test "a byte read of the flag lane answers IR, not the bottom of the event" {
    var unit = icu.Icu.init();
    unit.links[7] = 0x0000_0120 | icu.field.ir;

    const address = icu.slotAddress(7);
    try std.testing.expectEqual(@as(u32, 0x20), unit.read(address, 1));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(address + 1, 1));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(address + 2, 1));
    try std.testing.expectEqual(@as(u32, 0x00), unit.read(address + 3, 1));
}

test "a halfword read is cut to the half it names" {
    var unit = icu.Icu.init();
    unit.links[3] = 0x0000_0120 | icu.field.ir | icu.field.dtce;

    const address = icu.slotAddress(3);
    try std.testing.expectEqual(@as(u32, 0x0120), unit.read(address, 2));
    try std.testing.expectEqual(@as(u32, 0x0101), unit.read(address + 2, 2));
}

test "a byte store that takes IR down keeps the event number below it" {
    var unit = icu.Icu.init();
    unit.links[9] = 0x0000_0120 | icu.field.ir | icu.field.dtce;

    // The bitfield write a driver makes to acknowledge the interrupt.
    unit.write(icu.slotAddress(9) + 2, 1, 0x00);

    try std.testing.expectEqual(@as(u32, 0x120), unit.links[9] & icu.field.iels);
    try std.testing.expectEqual(@as(u32, 0), unit.links[9] & icu.field.ir);
    try std.testing.expect(unit.links[9] & icu.field.dtce != 0);
}

test "a byte store that does not name the flag lane leaves it latched" {
    var unit = icu.Icu.init();
    unit.links[4] = 0x0000_0033 | icu.field.ir;

    unit.write(icu.slotAddress(4), 1, 0x44);

    try std.testing.expectEqual(@as(u32, 0x44), unit.links[4] & icu.field.iels);
    try std.testing.expect(unit.links[4] & icu.field.ir != 0);
}

test "a byte store into the flag lane cannot raise a flag nothing latched" {
    var unit = icu.Icu.init();
    unit.links[5] = 0x0000_0012;

    unit.write(icu.slotAddress(5) + 2, 1, 0x01);

    try std.testing.expectEqual(@as(u32, 0), unit.links[5] & icu.field.ir);
    try std.testing.expectEqual(@as(u32, 0x12), unit.links[5] & icu.field.iels);
}

test "the top half of the event number survives a byte store to the low half" {
    var unit = icu.Icu.init();
    unit.links[11] = 0x0000_0120;

    unit.write(icu.slotAddress(11), 1, 0x21);

    try std.testing.expectEqual(@as(u32, 0x0121), unit.links[11] & icu.field.iels);
}

test "a lane the register does not occupy reads zero and stores nowhere" {
    var unit = icu.Icu.init();
    unit.links[2] = 0x0000_0044;

    // Byte 3 holds DTCE alone; the seven bits above it are reserved.
    unit.write(icu.slotAddress(2) + 3, 1, 0xFF);

    try std.testing.expectEqual(@as(u32, icu.field.dtce), unit.links[2] & ~icu.field.iels);
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(icu.slotAddress(2) + 3, 1));
}

test "a word store still reaches every field at once" {
    var unit = icu.Icu.init();
    unit.links[1] = icu.field.ir;

    unit.write(icu.slotAddress(1), 4, 0x0000_0099 | icu.field.dtce);

    try std.testing.expectEqual(@as(u32, 0x99), unit.links[1] & icu.field.iels);
    try std.testing.expect(unit.links[1] & icu.field.dtce != 0);
    try std.testing.expectEqual(@as(u32, 0), unit.links[1] & icu.field.ir);
}

test "a halfword store into the low half leaves the flag and DTCE standing" {
    var unit = icu.Icu.init();
    unit.links[6] = 0x0000_0001 | icu.field.ir | icu.field.dtce;

    unit.write(icu.slotAddress(6), 2, 0x0155);

    try std.testing.expectEqual(@as(u32, 0x0155), unit.links[6] & icu.field.iels);
    try std.testing.expect(unit.links[6] & icu.field.ir != 0);
    try std.testing.expect(unit.links[6] & icu.field.dtce != 0);
}

test "an access outside the table is not served" {
    var unit = icu.Icu.init();
    unit.write(icu.win_base + icu.win_span, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(icu.win_base + icu.win_span, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.links[icu.slots - 1]);
}

test "the unit carries an INTSELR bank that starts with every event on CPU0" {
    var unit = icu.Icu.init();
    try std.testing.expectEqual(icu.intsel.Core.cpu0, unit.select.coreFor(7));
    const window = unit.select.block();
    try std.testing.expectEqual(icu.intsel.base, window.base);
    unit.select.write(icu.intsel.wordAddress(0), 4, 1 << 7);
    try std.testing.expectEqual(icu.intsel.Core.cpu1, unit.select.coreFor(7));
}

test "the bus window serves each core its own event-link table" {
    var unit = icu.Icu.init();
    var issuer: chip_root.periph.registry.Issuer = .cpu1;
    unit.issuer = &issuer;
    const window = unit.block();
    window.writeFn(window.context, icu.slotAddress(5), 4, 0x42);
    try std.testing.expectEqual(@as(u32, 0x42), unit.cpu1[5]);
    try std.testing.expectEqual(@as(u32, 0), unit.links[5]);
    try std.testing.expectEqual(@as(u32, 0x42), window.readFn(window.context, icu.slotAddress(5), 4));
    issuer = .cpu0;
    try std.testing.expectEqual(@as(u32, 0), window.readFn(window.context, icu.slotAddress(5), 4));
    window.writeFn(window.context, icu.slotAddress(5), 4, 0x17);
    try std.testing.expectEqual(@as(u32, 0x17), unit.links[5]);
    try std.testing.expectEqual(@as(u32, 0x42), unit.cpu1[5]);
}

test "a unit with no issuer keeps every access on ICU0" {
    var unit = icu.Icu.init();
    const window = unit.block();
    window.writeFn(window.context, icu.slotAddress(2), 4, 0x9);
    try std.testing.expectEqual(@as(u32, 0x9), unit.links[2]);
    try std.testing.expect(unit.tableFor(.cpu1)[2] == 0);
}

test "an event raised on ICU1 latches there and pends the core it is given" {
    var core = FakeCore.init(std.testing.allocator);
    defer core.deinit();
    var unit = icu.Icu.init();
    unit.cpu1[4] = 0x55;
    try unit.raiseOn(.cpu1, &core, 0x55);
    try std.testing.expect(unit.cpu1[4] & icu.field.ir != 0);
    try std.testing.expect(!unit.latched(4));
    try std.testing.expectEqual(@as(u32, 1) << 4, try pendingBits(&core, 0));
    try core.writeWord(test_memmap.nvic.ispr, 0);
    try unit.rependOn(.cpu1, &core);
    try std.testing.expectEqual(@as(u32, 1) << 4, try pendingBits(&core, 0));
    unit.clearLatches();
    try std.testing.expect(unit.cpu1[4] & icu.field.ir == 0);
}

test "each core's DTCE bits are looked up in that core's own table" {
    var links = icu.Icu{};
    const event: u16 = 0x55;
    links.cpu1[3] = event | icu.field.dtce;
    links.links[7] = event;
    try std.testing.expectEqual(@as(?usize, 3), links.dtcSlotOn(.cpu1, event));
    try std.testing.expectEqual(@as(?usize, null), links.dtcSlotOn(.cpu0, event));
    try std.testing.expectEqual(@as(?usize, null), links.dtcSlotFor(event));
}

test "a descriptor running out takes DTCE down in its own core's table only" {
    var links = icu.Icu{};
    const event: u16 = 0x55;
    links.cpu1[3] = event | icu.field.dtce;
    links.links[3] = event | icu.field.dtce;
    links.clearDtceOn(.cpu1, 3);
    try std.testing.expectEqual(@as(u32, event), links.cpu1[3]);
    try std.testing.expectEqual(@as(u32, event | icu.field.dtce), links.links[3]);
}

test {
    _ = intsel;
    _ = irqcr;
    _ = nmi;
    _ = source;
}

const icu = @This();

const test_memmap = chip_root.core.memmap;

/// A stand-in for the core: the ICU only ever reaches the PPB, so a word map
/// is the whole of what it needs. Its two methods are called through `anytype`
/// from src/chip/periph/icu/icu.zig, so both are pub.
const FakeCore = struct {
    words: std.AutoHashMap(u32, u32),

    fn init(allocator: std.mem.Allocator) FakeCore {
        return .{ .words = std.AutoHashMap(u32, u32).init(allocator) };
    }

    fn deinit(self: *FakeCore) void {
        self.words.deinit();
    }

    pub fn readWord(self: *FakeCore, address: u32) !u32 {
        return self.words.get(address) orelse 0;
    }

    pub fn writeWord(self: *FakeCore, address: u32, value: u32) !void {
        try self.words.put(address, value);
    }
};

fn pendingBits(core: *FakeCore, word: u32) !u32 {
    return core.readWord(test_memmap.nvic.ispr + 4 * word);
}

test "multi-byte read of IRQCR window returns all addressed pin bytes" {
    var unit = Icu.init();
    const blk = unit.pinsBlock();
    blk.writeFn(blk.context, icu_base, 4, 0x03_02_01_00);
    try std.testing.expectEqual(@as(u32, 0x03_02_01_00), blk.readFn(blk.context, icu_base, 4));
    try std.testing.expectEqual(@as(u32, 0x02_01), blk.readFn(blk.context, icu_base + 1, 2));
}

test {
    _ = pin_irq;
}
