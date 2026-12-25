//! Host-driven pin edges reaching the ICU (RA8EMU-375).
//!
//! The user switches are driven from the host stream (RA8EMU-344), which
//! moves the pin but cannot pend anything on its own: on the part a pin only
//! feeds its IRQ channel while its PmnPFS.ISEL bit is set (HUM Ch 20,
//! PmnPFS b14), and the channel only fires on the sense IRQCRi.IRQMD picked
//! (HUM Ch 14.2.12): 00 falling, 01 rising, 10 both edges, 11 low level.
//!
//! So the host side queues each real level change as an Edge, and the board
//! boundary asks this file whether that edge fires before raising the
//! channel's event through the usual event path (links, DTC, then the ICU).
//!
//! LOW LEVEL is taken as a raise when the pin goes low. The IR latch then
//! holds the line until the handler clears it; a level still held after
//! that clear is not raised again. Nothing in the corpus selects low level
//! (the board code picks falling edge), so this stays the simple reading.
const irqcr = @import("irqcr.zig");
const pfs = @import("../pfs/pfs.zig");
const std = @import("std");

/// PmnPFS.ISEL: the pin is an IRQ input.
pub const isel: u32 = pfs.capabilities.field.isel;

/// Edges one boundary can hold. More are dropped and counted.
pub const capacity: usize = 8;

/// IRQCRi.IRQMD values.
pub const sense = struct {
    pub const falling: u8 = 0;
    pub const rising: u8 = 1;
    pub const both: u8 = 2;
    pub const low: u8 = 3;
};

/// One level change on a pin wired to an IRQ channel.
pub const Edge = struct {
    channel: u8 = 0,
    port: u8 = 0,
    pin: u4 = 0,
    falling: bool = false,
};

/// The edges waiting for the next boundary.
pub const Queue = struct {
    /// Zeroed, not undefined: a snapshot saves the whole array verbatim
    /// (RA8EMU-1183), so the slots past `len` must hold valid edges too.
    edges: [capacity]Edge = @splat(.{}),
    len: usize = 0,
    dropped: u32 = 0,

    pub fn push(self: *Queue, edge: Edge) void {
        if (self.len == capacity) {
            self.dropped +%= 1;
            return;
        }
        self.edges[self.len] = edge;
        self.len += 1;
    }

    /// Every queued edge, emptying the queue. The slice is valid until the
    /// next push.
    pub fn take(self: *Queue) []const Edge {
        const out = self.edges[0..self.len];
        self.len = 0;
        return out;
    }
};

/// Whether an edge in this direction matches the channel's IRQMD.
pub fn senses(mode: u8, falling: bool) bool {
    return switch (mode & irqcr.field.irqmd) {
        sense.falling, sense.low => falling,
        sense.rising => !falling,
        else => true,
    };
}

/// A pad can reach only its physical IRQ channel. Analog mode disables the
/// digital input; a wrong pad/channel quietly produces no event.
pub fn fires(pins: *const pfs.Pfs, modes: *const irqcr.Irqcr, edge: Edge) bool {
    if (edge.channel >= irqcr.channels) return false;
    const pad = pfs.capabilities.get(edge.port, edge.pin);
    const channel = pad.irq orelse return false;
    if (channel != edge.channel) return false;
    const entry = pins.pin(edge.port, edge.pin);
    if (entry & isel == 0 or entry & pfs.capabilities.field.asel != 0) return false;
    return senses(modes.pins[edge.channel], edge.falling);
}

/// The ICU event the edge's channel raises.
pub fn eventOf(edge: Edge) u16 {
    return irqcr.eventFor(edge.channel);
}

test "pin_irq Queue stores up to capacity, counts drops, and empties on take" {
    var q = Queue{};
    try std.testing.expectEqual(@as(usize, 0), q.take().len);
    for (0..capacity) |i| {
        q.push(.{ .channel = @intCast(i), .port = 1, .pin = @intCast(i), .falling = (i & 1) == 0 });
    }
    try std.testing.expectEqual(@as(u32, 0), q.dropped);
    q.push(.{ .channel = 9, .port = 2, .pin = 0, .falling = true });
    q.push(.{ .channel = 10, .port = 2, .pin = 1, .falling = false });
    try std.testing.expectEqual(@as(u32, 2), q.dropped);

    const taken = q.take();
    try std.testing.expectEqual(capacity, taken.len);
    try std.testing.expectEqual(@as(u8, 0), taken[0].channel);
    try std.testing.expectEqual(@as(u8, capacity - 1), taken[capacity - 1].channel);
    try std.testing.expectEqual(@as(usize, 0), q.len);
    try std.testing.expectEqual(@as(usize, 0), q.take().len);
}

test "pin_irq senses, fires, and eventOf enforce IRQMD, ISEL, ASEL, and pad channel" {
    try std.testing.expect(senses(sense.falling, true));
    try std.testing.expect(!senses(sense.falling, false));
    try std.testing.expect(!senses(sense.rising, true));
    try std.testing.expect(senses(sense.rising, false));
    try std.testing.expect(senses(sense.both, true));
    try std.testing.expect(senses(sense.both, false));
    try std.testing.expect(senses(sense.low, true));
    try std.testing.expect(!senses(sense.low, false));

    var found_port: u8 = 0;
    var found_pin: u4 = 0;
    var found_ch: u8 = 0;
    var found = false;
    outer: for (0..pfs.limits.port_count) |port| {
        for (0..16) |pin| {
            const pad = pfs.capabilities.get(@intCast(port), @intCast(pin));
            if (pad.irq) |ch| {
                if (pad.analog and ch < irqcr.channels) {
                    found_port = @intCast(port);
                    found_pin = @intCast(pin);
                    found_ch = ch;
                    found = true;
                    break :outer;
                }
            }
        }
    }
    try std.testing.expect(found);

    var pins = pfs.Pfs.init();
    var modes: irqcr.Irqcr = .{};
    modes.pins[found_ch] = sense.falling;
    const edge: Edge = .{ .channel = found_ch, .port = found_port, .pin = found_pin, .falling = true };

    // ISEL disabled -> does not fire.
    try std.testing.expect(!fires(&pins, &modes, edge));
    // Enable ISEL -> fires on falling, not on rising.
    const idx = pfs.Pfs.indexOf(found_port, found_pin);
    pins.entries[idx] = isel;
    try std.testing.expect(fires(&pins, &modes, edge));
    try std.testing.expect(!fires(&pins, &modes, .{ .channel = found_ch, .port = found_port, .pin = found_pin, .falling = false }));
    // Analog mode (ASEL) disables digital IRQ input.
    pins.entries[idx] = isel | pfs.capabilities.field.asel;
    try std.testing.expect(!fires(&pins, &modes, edge));
    // Wrong channel or out-of-range channel -> does not fire.
    pins.entries[idx] = isel;
    try std.testing.expect(!fires(&pins, &modes, .{ .channel = found_ch ^ 1, .port = found_port, .pin = found_pin, .falling = true }));
    try std.testing.expect(!fires(&pins, &modes, .{ .channel = irqcr.channels, .port = found_port, .pin = found_pin, .falling = true }));
    try std.testing.expectEqual(irqcr.eventFor(found_ch), eventOf(edge));
}
