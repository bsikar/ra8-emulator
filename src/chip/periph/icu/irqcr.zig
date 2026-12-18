//! IRQCRa/IRQCRb: the external-IRQ pins' detection sense and digital filter.
//!
//! Thirty-two external IRQ pins each get one control byte (HUM Ch 14.2.12
//! "IRQCRi : IRQ Control Register" p 535): IRQMD[1:0] picks the detection
//! sense, FCLKSEL[1:0] the filter's sampling clock, FLTEN turns the filter
//! on. The thirty-two bytes come in two runs, IRQCRa for channels 0..15 at
//! the top of R_ICU and IRQCRb for channels 16..31 four bytes past the end
//! of the first run, the gap and the offsets taken from
//! ra8_icu_regs.h's offset enum (k_ra8_icu_off_irqcra0 = 0x0000,
//! k_ra8_icu_off_irqcrb0 = 0x0014, k_ra8_icu_irqcrb_offset = 4).
//!
//! src/chip/periph/icu/icu.zig claimed only IELSR and said so in its own header: the
//! rest of the ICU was "nobody's yet". So these thirty-two bytes fell through
//! to the sparse register file, which takes any store and gives it back, and
//! the one ordering rule the part puts on them went unwatched.
//!
//! THE RULE: ra8_icu.h says over ra8_icu_configure_irq_pin that per HUM
//! 14.2.12 IRQCRi may only be rewritten while the matching IELSRn register
//! is 0, meaning while no event is routed, and that the caller must order
//! its init sequence accordingly. A firmware that changes a pin's sense or
//! filter while the ICU is still routing that pin's event is reconfiguring
//! an input the controller is actively watching.
//!
//! NOT REFUSED, AND NOT GUESSED. The manual phrases this as a prohibition
//! and nothing in this tree says what the part actually does with such a
//! store: whether it is dropped, taken late, or taken with a glitch on the
//! pin. So the store lands exactly as it always did and the run counts it,
//! the same cut the DOTF reversed-pair and OCTACLK early-release slices took
//! for prohibited states with an unstated consequence. A store that lands
//! the value already there is not a rewrite and is not counted.
//!
//! The routed question is asked of the live IELSR table rather than a copy,
//! so a firmware that unroutes the event, reconfigures, and routes it again
//! is quiet, which is the sequence the warning asks for.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Channel counts and where the two runs sit inside R_ICU
/// (ra8_icu_regs.h, verified there against FSP R_ICU_Type).
pub const channels: usize = 32;
pub const first_run: usize = 16;
pub const off_a: u32 = 0x0000;
pub const off_nmicr: u32 = 0x0010;
pub const off_b: u32 = 0x0014;

/// The window covers both runs and the four reserved bytes between them.
pub const win_span: u32 = off_b + first_run;

/// IRQCRi and NMICR fields (R01UH1129EJ0110 §13.2). Bits 2, 3 and 6 are reserved.
pub const field = struct {
    pub const irqmd: u8 = 0x03;
    pub const fclksel: u8 = 0x30;
    pub const flten: u8 = 0x80;
    pub const occupied: u8 = irqmd | fclksel | flten;
    pub const nmimd: u8 = 0x01;
    pub const nmicr_occupied: u8 = nmimd | fclksel | flten;
};

/// The ELC event number an IRQ channel raises. ra8_elc_regs.h gives IRQ0 as
/// event 0x001, IRQ1 as 0x002, IRQ12 as 0x00D, IRQ13 as 0x00E and IRQ15 as
/// 0x010, so the event is the channel plus one.
pub fn eventFor(channel: usize) u16 {
    return @intCast(channel + 1);
}

/// The channel a byte of this window belongs to, or null for the four
/// reserved bytes between the two runs.
pub fn channelAt(offset: u32) ?usize {
    if (offset < off_a + first_run) return @intCast(offset - off_a);
    if (offset < off_b) return null;
    if (offset < off_b + first_run) return @intCast(first_run + (offset - off_b));
    return null;
}

/// The thirty-two control bytes, NMICR, and the rewrites the manual forbids.
pub const Irqcr = struct {
    pins: [channels]u8 = @splat(0),
    nmicr: u8 = 0,
    /// Stores that changed a pin's byte while its event was routed.
    rewrites_while_routed: u32 = 0,

    /// A run that never configured a pin stays out of the report.
    pub fn quiet(self: *const Irqcr) bool {
        if (self.rewrites_while_routed != 0 or self.nmicr != 0) return false;
        for (self.pins) |pin| {
            if (pin != 0) return false;
        }
        return true;
    }

    pub fn read(self: *const Irqcr, offset: u32) u8 {
        if (offset == off_nmicr) return self.nmicr;
        const channel = channelAt(offset) orelse return 0;
        return self.pins[channel];
    }

    /// Take a store to `NMICR` (`+0x10`).
    pub fn storeNmicr(self: *Irqcr, value: u8) void {
        self.nmicr = value & field.nmicr_occupied;
    }

    /// Take a store. `routed` is whether the ICU currently links this
    /// channel's event to a line; the caller asks the live table, because
    /// only the owner of that table can.
    pub fn store(self: *Irqcr, offset: u32, value: u8, routed: bool) void {
        const channel = channelAt(offset) orelse return;
        const next = value & field.occupied;
        if (routed and next != self.pins[channel]) self.rewrites_while_routed +%= 1;
        self.pins[channel] = next;
    }

    /// How many pins this run configured, so the report can lead with the
    /// work before the warning.
    pub fn configured(self: *const Irqcr) usize {
        var count: usize = 0;
        for (self.pins) |pin| {
            if (pin != 0) count += 1;
        }
        return count;
    }
};

/// A pin's address, so a test does not have to redo the two-run arithmetic.
pub fn pinAddress(base: u32, channel: usize) u32 {
    if (channel < first_run) return base + off_a + @as(u32, @intCast(channel));
    return base + off_b + @as(u32, @intCast(channel - first_run));
}

const icu = chip_root.periph.icu;

const irqcr = @This();

const test_base = icu.icu_base;

fn unit() icu.Icu {
    return icu.Icu.init();
}

/// Route `channel`'s event to a line, the way ra8_isr_register does.
fn route(self: *icu.Icu, slot: usize, channel: usize) void {
    self.write(icu.slotAddress(slot), 4, irqcr.eventFor(channel));
}

test "the two runs sit where the offset table puts them" {
    try std.testing.expectEqual(@as(u32, test_base + 0x0000), irqcr.pinAddress(test_base, 0));
    try std.testing.expectEqual(@as(u32, test_base + 0x000F), irqcr.pinAddress(test_base, 15));
    try std.testing.expectEqual(@as(u32, test_base + 0x0014), irqcr.pinAddress(test_base, 16));
    try std.testing.expectEqual(@as(u32, test_base + 0x0023), irqcr.pinAddress(test_base, 31));
}

test "the four bytes between the runs belong to no channel" {
    try std.testing.expectEqual(@as(?usize, 15), irqcr.channelAt(0x0F));
    try std.testing.expectEqual(@as(?usize, null), irqcr.channelAt(0x10));
    try std.testing.expectEqual(@as(?usize, null), irqcr.channelAt(0x13));
    try std.testing.expectEqual(@as(?usize, 16), irqcr.channelAt(0x14));
}

test "a channel's event is its number plus one" {
    try std.testing.expectEqual(@as(u16, 0x001), irqcr.eventFor(0));
    try std.testing.expectEqual(@as(u16, 0x00D), irqcr.eventFor(12));
    try std.testing.expectEqual(@as(u16, 0x010), irqcr.eventFor(15));
}

test "a pin configured before anything is routed reads back and is quiet" {
    var self = unit();
    self.pins.store(irqcr.pinAddress(0, 3), irqcr.field.flten | 0x01, self.pinRouted(3));
    try std.testing.expectEqual(
        @as(u8, irqcr.field.flten | 0x01),
        self.pins.read(irqcr.pinAddress(0, 3)),
    );
    try std.testing.expectEqual(@as(u32, 0), self.pins.rewrites_while_routed);
}

test "the reserved bits of a pin do not stick" {
    var self = unit();
    self.pins.store(irqcr.pinAddress(0, 1), 0xFF, false);
    try std.testing.expectEqual(@as(u8, irqcr.field.occupied), self.pins.read(irqcr.pinAddress(0, 1)));
}

test "a store into the gap between the runs lands nowhere" {
    var self = unit();
    self.pins.store(0x10, 0xFF, false);
    try std.testing.expectEqual(@as(u8, 0), self.pins.read(0x10));
    try std.testing.expect(self.pins.quiet());
}

test "rewriting a pin while its event is routed is counted" {
    var self = unit();
    self.pins.store(irqcr.pinAddress(0, 5), 0x01, self.pinRouted(5));
    route(&self, 7, 5);
    try std.testing.expect(self.pinRouted(5));
    self.pins.store(irqcr.pinAddress(0, 5), 0x02, self.pinRouted(5));
    try std.testing.expectEqual(@as(u32, 1), self.pins.rewrites_while_routed);
    // The store still lands: nothing written down says the part drops it.
    try std.testing.expectEqual(@as(u8, 0x02), self.pins.read(irqcr.pinAddress(0, 5)));
}

test "storing the value already there is not a rewrite" {
    var self = unit();
    self.pins.store(irqcr.pinAddress(0, 5), 0x02, false);
    route(&self, 7, 5);
    self.pins.store(irqcr.pinAddress(0, 5), 0x02, self.pinRouted(5));
    try std.testing.expectEqual(@as(u32, 0), self.pins.rewrites_while_routed);
}

test "unrouting the event first is the sequence the warning asks for" {
    var self = unit();
    route(&self, 7, 9);
    self.write(icu.slotAddress(7), 4, 0);
    try std.testing.expect(!self.pinRouted(9));
    self.pins.store(irqcr.pinAddress(0, 9), 0x03, self.pinRouted(9));
    try std.testing.expectEqual(@as(u32, 0), self.pins.rewrites_while_routed);
}

test "a routed event on one channel does not gag its neighbour" {
    var self = unit();
    route(&self, 4, 20);
    self.pins.store(irqcr.pinAddress(0, 21), 0x01, self.pinRouted(21));
    try std.testing.expectEqual(@as(u32, 0), self.pins.rewrites_while_routed);
    self.pins.store(irqcr.pinAddress(0, 20), 0x01, self.pinRouted(20));
    try std.testing.expectEqual(@as(u32, 1), self.pins.rewrites_while_routed);
}

test "the window reads and writes through the block the ICU builds" {
    var self = unit();
    const b = self.pinsBlock();
    try std.testing.expectEqual(test_base, b.base);
    try std.testing.expectEqual(irqcr.win_span, b.size);
    b.writeFn(b.context, irqcr.pinAddress(test_base, 16), 1, 0x30);
    try std.testing.expectEqual(
        @as(u32, 0x30),
        b.readFn(b.context, irqcr.pinAddress(test_base, 16), 1),
    );
}

test "a word store at the top of the window reaches four pins at once" {
    var self = unit();
    const b = self.pinsBlock();
    route(&self, 2, 1);
    b.writeFn(b.context, test_base, 4, 0x03_02_01_03);
    try std.testing.expectEqual(@as(u8, 0x03), self.pins.read(0));
    try std.testing.expectEqual(@as(u8, 0x01), self.pins.read(1));
    try std.testing.expectEqual(@as(u8, 0x02), self.pins.read(2));
    try std.testing.expectEqual(@as(u8, 0x03), self.pins.read(3));
    // Only channel 1's event was routed, so only that lane is counted.
    try std.testing.expectEqual(@as(u32, 1), self.pins.rewrites_while_routed);
}

test "configured counts the pins a run actually programmed" {
    var self = unit();
    try std.testing.expectEqual(@as(usize, 0), self.pins.configured());
    self.pins.store(irqcr.pinAddress(0, 0), 0x01, false);
    self.pins.store(irqcr.pinAddress(0, 31), 0x80, false);
    try std.testing.expectEqual(@as(usize, 2), self.pins.configured());
    try std.testing.expect(!self.pins.quiet());
}
