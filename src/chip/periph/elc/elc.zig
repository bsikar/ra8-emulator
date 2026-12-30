//! ELC: the event link controller, which lets one event trigger a peripheral
//! without the CPU in the middle.
//!
//! A peripheral on this part raises a numbered event. The ICU decides which
//! NVIC line that event drives (src/chip/periph/icu/icu.zig); the ELC decides which
//! *peripheral* it drives, so an ADC conversion can start a DMA transfer or a
//! timer can start an ADC with no interrupt taken at all. It also owns the
//! only way firmware has to raise an event itself: the four software event
//! generators, ELSEGR0..3, which produce ELC_SWEVT0..3.
//!
//!   ELCR     (+0x000, 8b)  ELCON b7: the global enable for the whole block
//!   ELSEGRn  (+0x004, 8b, stride 4) WI b7, WE b6, SEG b0: software events
//!   ELSR[n]  (+0x020, 16b, stride 4) ELS [9:0]: the event peripheral n takes
//!   ELCSARx  (+0x100/4/8, 32b) security attribution, stored, not enforced
//!   ELCPARx  (+0x110/4/8, 32b) privilege attribution, stored, not enforced
//!
//! Built from ra8_hal/regs/elc.zig and HUM Ch 19 p 817..836 so the three-step
//! ELSEGR0 software-event sequence and peripheral event links actually fire
//! downstream consumers instead of falling through to a passive register file.
//!
//! The map itself, and which lanes of a word each register occupies, is
//! src/chip/periph/elc/regs.zig; this file is the behaviour behind it.
const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const regs = @import("regs.zig");

/// The link table lives next door; re-exported so a caller that has the
/// block also has the slot vocabulary.
pub const route = @import("route.zig");

/// Peripheral target mapping for ELSR[n] slots (HUM Table 19.2 & RA8E1).
pub const target = @import("target.zig");

/// Geometry, offsets and counts live with the map, and are re-exported so a
/// caller that has the block does not have to reach past it.
pub const win_base = regs.win_base;
pub const win_span = regs.win_span;
pub const off = regs.off;
pub const generators = regs.generators;
pub const links = regs.links;
pub const attributions = regs.attributions;

/// Field masks.
pub const field = struct {
    /// ELCR.ELCON b7: with this clear the block conducts nothing.
    pub const elcon: u8 = 0x80;
    /// ELSEGRn.WI b7: write inhibit. A write that sets it is discarded whole.
    const wi: u8 = 0x80;
    /// ELSEGRn.WE b6: write enable for SEG. Has to be set by an earlier write.
    const we: u8 = 0x40;
    /// ELSEGRn.SEG b0: generate the software event. Self-clearing.
    const seg: u8 = 0x01;
    /// ELSR.ELS [9:0]: the source event this peripheral slot listens for.
    pub const els: u16 = 0x03FF;
};

/// ELC_SWEVT0 is event 0x0CC (HUM Ch 19 Table 19.3), and the other three
/// follow it, so ELSEGRn generates event 0x0CC + n.
const swevt_base: u16 = 0x0CC;

fn softwareEvent(index: usize) u16 {
    return swevt_base + @as(u16, @intCast(index));
}

/// Why a trigger write generated nothing. Every one of these reads as success
/// on a sparse register file, which is the whole reason they are counted.
pub const Refusal = enum {
    /// The write set WI, so silicon discarded it without looking further.
    inhibited,
    /// SEG was written without WE armed by an earlier write.
    unarmed,
    /// ELCR.ELCON is clear, so the block is off.
    disabled,
};

/// Software events generated this boundary, drained by the board.
pub const Due = Bounded(u16, generators);

/// The link table, the generators, and the counters behind the report line.
pub const Elc = struct {
    elcr: u8 = 0,
    /// The live WE bit of each generator. WI reads back set, so it is not
    /// stored: it is a write-side gate, not a state bit.
    armed: [generators]bool = @splat(false),
    /// The ELSR slots and what has reached them (src/chip/periph/elc/route.zig).
    table: route.Table = .{},
    attribution: [attributions]u32 = @splat(0),
    pending: Due = .{},
    /// Software events actually generated.
    generated: u32 = 0,
    /// Trigger writes refused, by reason.
    inhibited: u32 = 0,
    unarmed: u32 = 0,
    disabled: u32 = 0,
    dropped_events: u32 = 0,
    sar_enforced: bool = false,
    sar_refused: u32 = 0,

    pub fn init() Elc {
        return .{};
    }

    /// A run that never touched the block stays out of the report.
    pub fn quiet(self: *const Elc) bool {
        return self.generated == 0 and self.refused() == 0 and self.table.quiet();
    }

    pub fn refused(self: *const Elc) u32 {
        return self.inhibited +| self.unarmed +| self.disabled;
    }

    /// Whether ELCR.ELCON is set. Nothing conducts while it is not.
    pub fn enabled(self: *const Elc) bool {
        return self.elcr & field.elcon != 0;
    }

    pub fn slotNonSecure(self: *const Elc, slot: usize) bool {
        if (slot < 32) return (self.attribution[0] & (@as(u32, 1) << @intCast(slot))) != 0;
        if (slot < 64) return (self.attribution[1] & (@as(u32, 1) << @intCast(slot - 32))) != 0;
        return false;
    }

    pub fn allowsAccess(self: *const Elc, slot: usize, nonsecure: bool) bool {
        if (!self.sar_enforced or !nonsecure) return true;
        return self.slotNonSecure(slot);
    }

    /// How many peripheral slots have a source event programmed.
    pub fn linkCount(self: *const Elc) u32 {
        return self.table.programmed();
    }

    /// The first peripheral slot linked to `event`, or null. Several slots may
    /// take the same source, so this answers "is anything listening" rather
    /// than standing in for the whole set; `table.takers` answers the set.
    pub fn target(self: *const Elc, event: u16) ?usize {
        return self.table.firstTaker(event);
    }

    /// Offer one event to the link table. The board calls this for EVERY
    /// event it raises, not just the four this block generates: on silicon a
    /// peripheral event reaches the ICU and the ELC at the same time, and
    /// which one acts on it is the firmware's choice, not the event's.
    ///
    /// The answer is deliberately not "it ran": what sits behind slot n is
    /// HUM Table 19.2 and is not in this tree, so a conducted event is
    /// counted at the slot and stops there. What is worth having anyway is
    /// the gate: with ELCON clear a linked event conducts NOTHING, and every
    /// register involved still reads back exactly as it would working.
    pub fn conduct(self: *Elc, event: u16) route.Arrival {
        return self.table.offer(event, self.enabled());
    }

    /// Offer one event to the link table and return the matched ELSR[n] slot hits
    /// so the board can dispatch downstream peripheral actions.
    pub fn conductDetailed(self: *Elc, event: u16) route.Offer {
        return self.table.offerDetailed(event, self.enabled());
    }

    /// The software events generated since the last drain. The board raises
    /// each into the ICU at the chunk boundary, the same seam the serial
    /// block's interrupts go through.
    pub fn takeEvents(self: *Elc) Due {
        const due = self.pending;
        self.pending = .{};
        return due;
    }

    /// A read of any width: the word the access lands in, cut to the lanes it
    /// names. A lane the register does not occupy reads zero, because on the
    /// part it is reserved space and not the register beside it.
    pub fn read(self: *Elc, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const reg = regs.decode(lanes.word(offset)) orelse return 0;
        return lanes.part(self.wordValue(reg), lanes.lane(offset), width);
    }

    /// A store of any width, folded into the word it lands in so the lanes it
    /// does not name keep what they had. ELS is ten bits across two, so the
    /// byte store at ELSR+1 that carries the top of an event number reaches
    /// the top of the register and not the bottom.
    pub fn write(self: *Elc, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        const reg = regs.decode(lanes.word(offset)) orelse return;
        const at = lanes.lane(offset);
        // Reserved lanes only. Nothing happens on the part, so nothing happens
        // here: not a trigger, not a stored value, and not a refusal either.
        if (!regs.reaches(reg, at, width)) return;
        const next = lanes.merge(self.wordValue(reg), at, width, value) & regs.occupied(reg);
        switch (reg) {
            .control => self.elcr = @truncate(next),
            .generator => |index| self.writeGenerator(index, @truncate(next)),
            .link => |index| self.table.latch(index, @truncate(next)),
            .attribution => |index| self.attribution[index] = next,
        }
    }

    /// What a whole word in the window reads as, before it is cut to width.
    fn wordValue(self: *const Elc, reg: regs.Reg) u32 {
        return switch (reg) {
            .control => self.elcr,
            .generator => |index| self.readGenerator(index),
            .link => |index| self.table.els[index],
            .attribution => |index| self.attribution[index],
        };
    }

    /// WI reads back set, so a driver reading the register before writing it
    /// sees a write-inhibited generator, which is what it is. SEG is
    /// self-clearing and never reads back as one.
    fn readGenerator(self: *const Elc, index: usize) u32 {
        return field.wi | (if (self.armed[index]) field.we else 0);
    }

    /// The three-step sequence, as bits rather than as a step counter:
    /// 0x00 clears WE, 0x40 arms it, 0x41 fires. A write that sets WI is
    /// discarded whole (that is what the bit means), and SEG only takes when
    /// an earlier write already armed WE, so the single 0x41 store a driver
    /// reaches for first generates nothing on silicon. FSP writes all three
    /// (ELC_ELSEGRN_STEP1..3 in r_elc.c) for exactly this reason.
    fn writeGenerator(self: *Elc, index: usize, value: u8) void {
        if (value & field.wi != 0) {
            self.inhibited +%= 1;
            return;
        }
        const was_armed = self.armed[index];
        self.armed[index] = value & field.we != 0;
        if (value & field.seg == 0) return;
        if (!was_armed or !self.armed[index]) {
            self.unarmed +%= 1;
            return;
        }
        self.generate(index);
    }

    /// Fire software event index, if the block is switched on at all. The
    /// generator disarms afterwards, so each event costs its own sequence.
    fn generate(self: *Elc, index: usize) void {
        self.armed[index] = false;
        if (!self.enabled()) {
            self.disabled +%= 1;
            return;
        }
        self.generated +%= 1;
        self.pending.append(softwareEvent(index)) catch {
            self.dropped_events +%= 1;
        };
    }

    pub fn block(self: *Elc) periph.Block {
        return .{
            .name = "ELC event links",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Elc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Elc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one ELSEGR generator, so a test or a later slice does not
/// redo the arithmetic.
pub fn generatorAddress(index: usize) u32 {
    return win_base + off.elsegr + off.elsegr_stride * @as(u32, @intCast(index));
}

/// The address of one ELSR peripheral slot.
pub fn linkAddress(index: usize) u32 {
    return win_base + off.elsr + off.elsr_stride * @as(u32, @intCast(index));
}

const elc = @This();

/// A generator sequence the hardware accepts: unlock, arm, fire.
const step = struct {
    const unlock: u32 = 0x00;
    const arm: u32 = 0x40;
    const trigger: u32 = 0x41;
};

fn fire(unit: *elc.Elc, index: usize) void {
    const address = elc.generatorAddress(index);
    unit.write(address, 1, step.unlock);
    unit.write(address, 1, step.arm);
    unit.write(address, 1, step.trigger);
}

fn enable(unit: *elc.Elc) void {
    unit.write(elc.win_base + elc.off.elcr, 1, elc.field.elcon);
}

test "the block is off at reset and nothing is linked" {
    var unit = elc.Elc.init();
    try std.testing.expect(!unit.enabled());
    try std.testing.expectEqual(@as(u32, 0), unit.linkCount());
    try std.testing.expect(unit.quiet());
}

test "ELCR.ELCON switches the block on" {
    var unit = elc.Elc.init();
    enable(&unit);
    try std.testing.expect(unit.enabled());
    try std.testing.expectEqual(@as(u32, elc.field.elcon), unit.read(elc.win_base, 1));
}

test "the three-step sequence generates a software event" {
    var unit = elc.Elc.init();
    enable(&unit);
    fire(&unit, 0);
    try std.testing.expectEqual(@as(u32, 1), unit.generated);
    const due = unit.takeEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(elc.softwareEvent(0), due.get(0));
}

test "each generator produces its own event number" {
    var unit = elc.Elc.init();
    enable(&unit);
    for (0..elc.generators) |index| {
        fire(&unit, index);
    }
    const due = unit.takeEvents();
    try std.testing.expectEqual(elc.generators, due.len);
    for (0..elc.generators) |index| {
        try std.testing.expectEqual(elc.softwareEvent(index), due.get(index));
    }
    try std.testing.expectEqual(@as(u16, 0x0CC), elc.softwareEvent(0));
    try std.testing.expectEqual(@as(u16, 0x0CF), elc.softwareEvent(3));
}

test "a bare trigger write with no arming step generates nothing" {
    var unit = elc.Elc.init();
    enable(&unit);
    unit.write(elc.generatorAddress(0), 1, step.trigger);
    try std.testing.expectEqual(@as(u32, 0), unit.generated);
    try std.testing.expectEqual(@as(u32, 1), unit.unarmed);
    try std.testing.expectEqual(@as(usize, 0), unit.takeEvents().len);
}

test "a write that sets WI is discarded whole" {
    var unit = elc.Elc.init();
    enable(&unit);
    unit.write(elc.generatorAddress(0), 1, elc.field.wi | elc.field.we | elc.field.seg);
    try std.testing.expectEqual(@as(u32, 1), unit.inhibited);
    try std.testing.expectEqual(@as(u32, 0), unit.generated);
    try std.testing.expectEqual(@as(u32, 0), unit.unarmed);
}

test "a generator disarms after firing, so a second event needs its own sequence" {
    var unit = elc.Elc.init();
    enable(&unit);
    fire(&unit, 0);
    unit.write(elc.generatorAddress(0), 1, step.trigger);
    try std.testing.expectEqual(@as(u32, 1), unit.generated);
    try std.testing.expectEqual(@as(u32, 1), unit.unarmed);
}

test "the unlock step disarms a generator left armed" {
    var unit = elc.Elc.init();
    enable(&unit);
    const address = elc.generatorAddress(1);
    unit.write(address, 1, step.unlock);
    unit.write(address, 1, step.arm);
    unit.write(address, 1, step.unlock);
    unit.write(address, 1, step.trigger);
    try std.testing.expectEqual(@as(u32, 0), unit.generated);
    try std.testing.expectEqual(@as(u32, 1), unit.unarmed);
}

test "WI reads back set and WE follows the arming step" {
    var unit = elc.Elc.init();
    const address = elc.generatorAddress(2);
    try std.testing.expectEqual(@as(u32, elc.field.wi), unit.read(address, 1));
    unit.write(address, 1, step.unlock);
    unit.write(address, 1, step.arm);
    try std.testing.expectEqual(@as(u32, elc.field.wi | elc.field.we), unit.read(address, 1));
}

test "SEG never reads back as one" {
    var unit = elc.Elc.init();
    enable(&unit);
    fire(&unit, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(elc.generatorAddress(0), 1) & elc.field.seg);
}

test "a full sequence with ELCON clear generates nothing and says so" {
    var unit = elc.Elc.init();
    fire(&unit, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.generated);
    try std.testing.expectEqual(@as(u32, 1), unit.disabled);
    try std.testing.expectEqual(@as(usize, 0), unit.takeEvents().len);
}

test "ELSR links a peripheral slot to a source event" {
    var unit = elc.Elc.init();
    unit.write(elc.linkAddress(7), 2, elc.softwareEvent(0));
    try std.testing.expectEqual(@as(u32, 1), unit.linkCount());
    try std.testing.expectEqual(@as(?usize, 7), unit.target(elc.softwareEvent(0)));
    try std.testing.expectEqual(@as(u32, elc.softwareEvent(0)), unit.read(elc.linkAddress(7), 2));
}

test "ELS zero is no link, so event zero never matches" {
    var unit = elc.Elc.init();
    try std.testing.expectEqual(@as(?usize, null), unit.target(0));
    unit.write(elc.linkAddress(3), 2, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.linkCount());
}

test "generating a software event does not conduct it: the board raises it" {
    var unit = elc.Elc.init();
    enable(&unit);
    unit.write(elc.linkAddress(12), 2, elc.softwareEvent(1));
    fire(&unit, 1);
    try std.testing.expectEqual(@as(u32, 1), unit.generated);
    try std.testing.expectEqual(@as(u32, 0), unit.table.delivered);
    try std.testing.expectEqual(@as(usize, 1), unit.takeEvents().len);
}

test "an event offered to a linked slot conducts and is counted there" {
    var unit = elc.Elc.init();
    enable(&unit);
    unit.write(elc.linkAddress(12), 2, elc.softwareEvent(1));
    try std.testing.expectEqual(
        elc.route.Arrival.conducted,
        unit.conduct(elc.softwareEvent(1)),
    );
    try std.testing.expectEqual(@as(u32, 1), unit.table.arrivalsAt(12));
}

test "an event no slot links is unrouted rather than refused" {
    var unit = elc.Elc.init();
    enable(&unit);
    try std.testing.expectEqual(elc.route.Arrival.unrouted, unit.conduct(0x120));
    try std.testing.expectEqual(@as(u32, 1), unit.table.unrouted);
    try std.testing.expectEqual(@as(u32, 0), unit.table.delivered);
}

test "with ELCON clear a linked event is lost, and every register still reads back" {
    var unit = elc.Elc.init();
    unit.write(elc.linkAddress(3), 2, 0x120);
    try std.testing.expectEqual(elc.route.Arrival.blocked, unit.conduct(0x120));
    try std.testing.expectEqual(@as(u32, 1), unit.table.blocked);
    try std.testing.expectEqual(@as(u32, 0), unit.table.arrivalsAt(3));
    try std.testing.expectEqual(@as(u32, 0x120), unit.read(elc.linkAddress(3), 2));
}

test "two slots on one source both take a conducted event" {
    var unit = elc.Elc.init();
    enable(&unit);
    unit.write(elc.linkAddress(0), 2, 0x080);
    unit.write(elc.linkAddress(41), 2, 0x080);
    try std.testing.expectEqual(elc.route.Arrival.conducted, unit.conduct(0x080));
    try std.testing.expectEqual(@as(u32, 1), unit.table.arrivalsAt(0));
    try std.testing.expectEqual(@as(u32, 1), unit.table.arrivalsAt(41));
    try std.testing.expectEqual(@as(u32, 2), unit.table.delivered);
}

test "draining the pending set empties it" {
    var unit = elc.Elc.init();
    enable(&unit);
    fire(&unit, 0);
    try std.testing.expectEqual(@as(usize, 1), unit.takeEvents().len);
    try std.testing.expectEqual(@as(usize, 0), unit.takeEvents().len);
}

test "attribution registers are stored and read back" {
    var unit = elc.Elc.init();
    unit.write(elc.win_base + elc.off.elcsara, 4, 0xDEAD_BEEF);
    unit.write(elc.win_base + elc.off.elcpara + 8, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), unit.read(elc.win_base + elc.off.elcsara, 4));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.read(elc.win_base + elc.off.elcpara + 8, 4));
}

test "the window covers every register and the block claims it once" {
    var unit = elc.Elc.init();
    const block = unit.block();
    try std.testing.expect(block.covers(elc.win_base));
    try std.testing.expect(block.covers(elc.linkAddress(elc.links - 1)));
    try std.testing.expect(block.covers(elc.win_base + elc.off.elcpara + 8));
    try std.testing.expect(!block.covers(elc.win_base + elc.win_span));
}

test "the block answers through the bus at its own window" {
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = elc.Elc.init();
    try bus.add(unit.block());
    bus.write(elc.win_base, 1, elc.field.elcon);
    try std.testing.expect(unit.enabled());
    bus.write(elc.generatorAddress(0), 1, step.unlock);
    bus.write(elc.generatorAddress(0), 1, step.arm);
    bus.write(elc.generatorAddress(0), 1, step.trigger);
    try std.testing.expectEqual(@as(u32, 1), unit.generated);
}

test "a touched block is not quiet" {
    var unit = elc.Elc.init();
    try std.testing.expect(unit.quiet());
    unit.write(elc.linkAddress(0), 2, elc.softwareEvent(3));
    try std.testing.expect(!unit.quiet());
}

test "the high byte of ELS is the high byte, not the low one" {
    var unit = elc.Elc.init();
    // A driver that only has the top bits to set writes the second byte:
    // event 0x120 is 0x20 low, 0x01 high.
    unit.write(elc.linkAddress(5), 1, 0x20);
    unit.write(elc.linkAddress(5) + 1, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x120), unit.read(elc.linkAddress(5), 2));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(elc.linkAddress(5) + 1, 1));
    try std.testing.expectEqual(@as(?usize, 5), unit.target(0x120));
}

test "a byte store into ELSR leaves the other byte where it was" {
    var unit = elc.Elc.init();
    unit.write(elc.linkAddress(2), 2, 0x0123);
    unit.write(elc.linkAddress(2), 1, 0x45);
    try std.testing.expectEqual(@as(u32, 0x0145), unit.read(elc.linkAddress(2), 2));
    try std.testing.expectEqual(@as(?usize, 2), unit.target(0x0145));
}

test "the reserved half above ELSR is not the slot" {
    var unit = elc.Elc.init();
    unit.write(elc.linkAddress(9), 2, elc.softwareEvent(0));
    unit.write(elc.linkAddress(9) + 2, 2, 0x03FF);
    try std.testing.expectEqual(@as(u32, elc.softwareEvent(0)), unit.read(elc.linkAddress(9), 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(elc.linkAddress(9) + 2, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.linkCount());
}

test "a store to the reserved bytes above a generator triggers nothing" {
    var unit = elc.Elc.init();
    enable(&unit);
    unit.write(elc.generatorAddress(0), 1, step.unlock);
    unit.write(elc.generatorAddress(0), 1, step.arm);
    unit.write(elc.generatorAddress(0) + 2, 1, step.trigger);
    try std.testing.expectEqual(@as(u32, 0), unit.generated);
    try std.testing.expectEqual(@as(u32, 0), unit.unarmed);
    try std.testing.expectEqual(@as(u32, 0), unit.inhibited);
    // The arming step is still standing, so the real trigger still fires.
    unit.write(elc.generatorAddress(0), 1, step.trigger);
    try std.testing.expectEqual(@as(u32, 1), unit.generated);
}

test "a reserved byte of a generator reads zero, not the register beside it" {
    var unit = elc.Elc.init();
    try std.testing.expectEqual(@as(u32, elc.field.wi), unit.read(elc.generatorAddress(1), 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(elc.generatorAddress(1) + 1, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(elc.generatorAddress(1) + 3, 1));
}

test "a word access to a generator carries the byte and drops the rest" {
    var unit = elc.Elc.init();
    enable(&unit);
    // FSP writes the byte, but a word store of the same value is the same
    // register: the three reserved bytes above it are not.
    unit.write(elc.generatorAddress(3), 4, step.arm);
    unit.write(elc.generatorAddress(3), 4, step.trigger);
    try std.testing.expectEqual(@as(u32, 1), unit.generated);
    try std.testing.expectEqual(@as(u32, elc.field.wi), unit.read(elc.generatorAddress(3), 4));
}

test "ELCR is one byte, and the bytes above it are not the block's enable" {
    var unit = elc.Elc.init();
    unit.write(elc.win_base + 1, 1, elc.field.elcon);
    try std.testing.expect(!unit.enabled());
    unit.write(elc.win_base, 1, elc.field.elcon);
    try std.testing.expect(unit.enabled());
    try std.testing.expectEqual(@as(u32, elc.field.elcon), unit.read(elc.win_base, 4));
}

test "a narrow access to an attribution word names its own bytes" {
    var unit = elc.Elc.init();
    unit.write(elc.win_base + elc.off.elcsara, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xBEEF), unit.read(elc.win_base + elc.off.elcsara, 2));
    try std.testing.expectEqual(@as(u32, 0xDEAD), unit.read(elc.win_base + elc.off.elcsara + 2, 2));
    unit.write(elc.win_base + elc.off.elcsara + 2, 2, 0x1234);
    try std.testing.expectEqual(
        @as(u32, 0x1234_BEEF),
        unit.read(elc.win_base + elc.off.elcsara, 4),
    );
}

test "a reserved word in the window answers zero and keeps nothing" {
    var unit = elc.Elc.init();
    const reserved = elc.win_base + 0x014;
    unit.write(reserved, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(reserved, 4));
    try std.testing.expect(unit.quiet());
}

test {
    _ = regs;
    _ = route;
    _ = target;
}

test "refused saturates when individual refusal counters sum past maxInt(u32)" {
    var unit = elc.Elc.init();
    unit.inhibited = std.math.maxInt(u32);
    unit.unarmed = 5;
    unit.disabled = 3;
    try std.testing.expectEqual(std.math.maxInt(u32), unit.refused());
    try std.testing.expect(!unit.quiet());
}

test "ELCSAR TrustZone check gates Non-Secure ELSR slots when enforced" {
    var unit = elc.Elc.init();
    unit.sar_enforced = true;
    try std.testing.expect(unit.allowsAccess(3, false));
    try std.testing.expect(!unit.allowsAccess(3, true));
    unit.write(elc.win_base + elc.off.elcsara, 4, @as(u32, 1) << 3);
    try std.testing.expect(unit.allowsAccess(3, true));
}
