//! GPIO / PORT: the pins every app on this board touches first.
//!
//! The RA8D2 puts PORT0..PORT14 at 0x4040_0000 on a 0x20 stride, and the FSP
//! ioport driver reaches them through the combined PCNTR registers rather than
//! the byte-wide aliases (HUM Ch 20.2 p 730-736, ra8_hal/regs/port.zig):
//!
//!   PCNTR1 = {PODR[31:16], PDR[15:0]}  RW  direction and output latch
//!   PCNTR2 = {EIDR[31:16], PIDR[15:0]}  R  live pin level
//!   PCNTR3 = {PORR[31:16], POSR[15:0]}  W  atomic clear / atomic set
//!   PCNTR4 = {EORR[31:16], EOSR[15:0]} RW  event output, unmodelled
//!
//! Until now these addresses fell through to the sparse register file, and
//! that file cannot be honest about a pin: PCNTR2 is a different register from
//! PCNTR1, so a firmware that drove a pin high and read the level back got the
//! alternating zero/ones stand-in instead of its own output, and a blink loop
//! that waits for its own LED could not be believed either way. A port is a
//! latch and a direction mask, which is small enough to model exactly, so this
//! models it exactly.
//!
//! PIDR follows the hardware rule: an
//! output pin reads back the latch it drives, an input pin reads whatever is
//! externally driven onto it, and anything else reads zero. The three EK-RA8D2
//! user LEDs live here too, as observability (level and edge count, reported
//! at the end of a run). Pins the board pulls high (the user switches,
//! src/board/switches.zig) are the board's to name through pullUp(); a pulled
//! pin reads high with nothing driving it.

const std = @import("std");

const capabilities = @import("../pfs/capabilities.zig");
const observers_mod = @import("observers.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const regs = @import("regs.zig");

/// Pin models (RA8EMU-497), reached through here because root.zig is full.
pub const pins = @import("pins.zig");

/// PORT geometry (HUM Ch 20.2 p 730). The Non-secure alias is folded onto this
/// base by the bus before anything here sees it.
pub const win_base: u32 = 0x4040_0000;
pub const port_stride: u32 = 0x20;
pub const port_count: u32 = 15;
pub const win_span: u32 = port_stride * port_count;

const pins_per_port: u32 = 16;

pub const pcntr1: u32 = regs.off.pcntr1;
pub const pcntr2: u32 = regs.off.pcntr2;
pub const pcntr3: u32 = regs.off.pcntr3;
pub const pcntr4: u32 = regs.off.pcntr4;

const half_shift: u5 = regs.half_shift;
const half_mask: u32 = regs.half_mask;

/// One PORT instance. Four 16-bit halves is the whole of it: what the firmware
/// drives, which way each pin faces, and which pins the board drives back.
const Port = struct {
    /// Direction, 1 = output.
    pdr: u16 = 0,
    /// Output-data latch.
    podr: u16 = 0,
    /// Pins whose input level comes from outside the firmware.
    in_ovr: u16 = 0,
    /// The level those pins are driven to.
    in_lvl: u16 = 0,
    /// PCNTR4 event output set/reset masks and EIDR latched level (ELC_PORT1..4).
    eosr: u16 = 0,
    eorr: u16 = 0,
    eidr: u16 = 0,

    /// What PIDR reads: driven outputs, plus externally-driven inputs.
    fn level(self: Port) u16 {
        const driven = self.podr & self.pdr;
        const inputs = ~self.pdr & self.in_ovr & self.in_lvl;
        return driven | inputs;
    }
};

/// A board LED: where it sits, and what colour it emits when driven high for
/// the board view and end-of-run diagnostics.
const Led = struct {
    port: u8,
    pin: u4,
    rgb565: u16,
    name: []const u8,
};

pub const led_count: usize = 3;

pub const leds = [led_count]Led{
    .{ .port = 6, .pin = 0, .rgb565 = 0x001F, .name = "LED1 BLUE  P600" },
    .{ .port = 3, .pin = 3, .rgb565 = 0x07E0, .name = "LED2 GREEN P303" },
    .{ .port = 10, .pin = 7, .rgb565 = 0xF800, .name = "LED3 RED   PA07" },
};

pub const Gpio = struct {
    pub const EventOrigin = enum { firmware, external };
    /// A listener for a live port level changing.
    pub const EventTap = struct {
        context: *anyopaque,
        changedFn: *const fn (*anyopaque, u8, u16, u16, EventOrigin) void,
    };

    pub const ObserverRegistry = observers_mod.Registry(Gpio);
    pub const Observer = ObserverRegistry.Observer;
    pub const ObserverError = observers_mod.Error;

    ports: [port_count]Port = @splat(.{}),
    /// Last level seen on each board LED, and how many times it changed.
    led_level: [led_count]u1 = @splat(0),
    led_edges: [led_count]u32 = @splat(0),
    /// Stores into PCNTR2, which the pads drive and firmware does not.
    refused: u32 = 0,
    /// Stores asking for a direction that a written pad cannot support.
    direction_refused: u32 = 0,
    observers: ObserverRegistry = .{},
    event_tap: ?EventTap = null,
    /// Device models wired to single pins with --attach.
    wired: pins.Pins = .{},
    /// Pins the board pulls high, per port. Wiring, set once by the board;
    /// reset and release fall back to it.
    pull_ups: [port_count]u16 = @splat(0),

    pub fn init() Gpio {
        var self = Gpio{};
        self.reset();
        return self;
    }

    /// Reset is not just zeroing: a pin the board pulls high has to read
    /// high, or a firmware poll of a released switch sees a press that never
    /// happened.
    pub fn reset(self: *Gpio) void {
        self.ports = @splat(.{});
        self.led_level = @splat(0);
        self.led_edges = @splat(0);
        self.refused = 0;
        self.direction_refused = 0;
        for (&self.ports, self.pull_ups) |*port, high| {
            port.in_ovr = high;
            port.in_lvl = high;
        }
        self.wired.reconnect(self);
    }

    /// The board pulls `pin` high: it reads high whenever nothing drives it.
    pub fn pullUp(self: *Gpio, port: u8, pin: u4) void {
        if (port >= port_count) return;
        const bit = @as(u16, 1) << pin;
        self.pull_ups[port] |= bit;
        self.ports[port].in_ovr |= bit;
        self.ports[port].in_lvl |= bit;
    }

    /// Register a GPIO port-change observer without clobbering existing ones.
    pub fn observe(
        self: *Gpio,
        context: *anyopaque,
        changedFn: *const fn (*anyopaque, *Gpio, u8) void,
    ) ObserverError!void {
        return self.addObserver(context, changedFn);
    }

    pub fn addObserver(
        self: *Gpio,
        context: *anyopaque,
        changedFn: *const fn (*anyopaque, *Gpio, u8) void,
    ) ObserverError!void {
        return self.observers.add(.{ .context = context, .changedFn = changedFn });
    }

    pub fn removeObserver(
        self: *Gpio,
        context: *anyopaque,
        changedFn: *const fn (*anyopaque, *Gpio, u8) void,
    ) bool {
        return self.observers.remove(context, changedFn);
    }

    pub fn observeEvents(self: *Gpio, tap: EventTap) void {
        self.event_tap = tap;
    }

    fn notify(self: *Gpio, port: u8, before: u16, origin: EventOrigin) void {
        self.wired.portChanged(self, port);
        const levels = self.ports[port].level();
        if (self.event_tap) |tap| tap.changedFn(tap.context, port, levels, before ^ levels, origin);
        self.observers.notify(self, port);
    }

    pub fn setInput(self: *Gpio, port: u8, pin: u4, high: bool) void {
        if (port >= port_count) return;
        const before = self.ports[port].level();
        const bit = @as(u16, 1) << pin;
        self.ports[port].in_ovr |= bit;
        if (high) {
            self.ports[port].in_lvl |= bit;
        } else {
            self.ports[port].in_lvl &= ~bit;
        }
        if (self.ports[port].level() != before) self.notify(port, before, .external);
    }

    /// Stop driving a pin from outside (a part unplugged, RA8EMU-212): it
    /// falls back to its pull state. A pin the board pulls high reads high;
    /// this model has no pin pull register, so every other input reads low
    /// with nothing driving it.
    pub fn release(self: *Gpio, port: u8, pin: u4) void {
        if (port >= port_count) return;
        const before = self.ports[port].level();
        const bit = @as(u16, 1) << pin;
        self.ports[port].in_ovr &= ~bit;
        self.ports[port].in_lvl &= ~bit;
        if (self.pull_ups[port] & bit != 0) {
            self.ports[port].in_ovr |= bit;
            self.ports[port].in_lvl |= bit;
        }
        if (self.ports[port].level() != before) self.notify(port, before, .external);
    }

    fn getInput(self: *const Gpio, port: u8, pin: u4) bool {
        if (port >= port_count) return false;
        return (self.ports[port].in_lvl & (@as(u16, 1) << pin)) != 0;
    }

    /// The level a pin actually sits at, which is what PIDR answers.
    pub fn pinLevel(self: *const Gpio, port: u8, pin: u4) bool {
        if (port >= port_count) return false;
        return (self.ports[port].level() & (@as(u16, 1) << pin)) != 0;
    }

    pub fn portLevel(self: *const Gpio, port: u8) u16 {
        if (port >= port_count) return 0;
        return self.ports[port].level();
    }

    pub fn ledLevel(self: *const Gpio, index: usize) u1 {
        if (index >= led_count) return 0;
        return self.led_level[index];
    }

    pub fn ledEdges(self: *const Gpio, index: usize) u32 {
        if (index >= led_count) return 0;
        return self.led_edges[index];
    }

    /// How many stores the port refused, for the run report.
    pub fn refusedStores(self: *const Gpio) u32 {
        return self.refused;
    }

    pub fn quiet(self: *const Gpio) bool {
        for (self.led_edges) |edges| {
            if (edges != 0) return false;
        }
        return true;
    }

    /// Apply a new output latch and count any board-LED edge it caused. Every
    /// write path goes through here so PCNTR1 and PCNTR3 are counted alike.
    fn setLatch(self: *Gpio, index: u32, next: u16) void {
        const port = &self.ports[index];
        const before = port.podr;
        if (before == next) return;
        port.podr = next;
        for (leds, 0..) |led, i| {
            if (led.port != index) continue;
            const bit = @as(u16, 1) << led.pin;
            const was: u1 = if ((before & bit) != 0) 1 else 0;
            const now: u1 = if ((next & bit) != 0) 1 else 0;
            if (was == now) continue;
            self.led_level[i] = now;
            self.led_edges[i] += 1;
        }
    }

    /// A read of any width. The window is 32-bit registers spelled as pairs
    /// of 16-bit ones, so the word the access lands in answers it and the
    /// answer is then cut to the lanes the access names.
    pub fn readReg(self: *const Gpio, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const index = offset / port_stride;
        if (index >= port_count) return 0;
        const local = offset % port_stride;
        return regs.part(self.wordValue(index, regs.word(local)), regs.lane(local), width);
    }

    fn setDirection(self: *Gpio, index: u32, requested: u16, written: u16) void {
        var next: u16 = 0;
        for (0..pins_per_port) |pin| {
            const bit = @as(u16, 1) << @as(u4, @intCast(pin));
            if (capabilities.get(index, @intCast(pin)).direction(requested & bit != 0)) next |= bit;
        }
        if ((next ^ requested) & written != 0) self.direction_refused +%= 1;
        self.ports[index].pdr = next;
    }

    /// What a whole PCNTR word reads as.
    fn wordValue(self: *const Gpio, index: u32, word: u32) u32 {
        const port = self.ports[index];
        return switch (word) {
            regs.off.pcntr1 => (@as(u32, port.podr) << half_shift) | @as(u32, port.pdr),
            regs.off.pcntr2 => (@as(u32, port.eidr) << half_shift) | @as(u32, port.level()),
            // PCNTR3 is write-only and PCNTR4's event output is unmodelled;
            // both read zero rather than borrowing the sparse file's toggle.
            else => 0,
        };
    }

    /// A store of any width, judged on the word it lands in and on the byte
    /// lanes it actually names. A halfword at +0x02 is PODR alone: it moves
    /// the latch and leaves the direction mask below it untouched.
    pub fn applyWrite(self: *Gpio, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        const index = offset / port_stride;
        if (index >= port_count) return;
        const local = offset % port_stride;
        const word = regs.word(local);
        const lane = regs.lane(local);
        if (regs.readOnly(word)) {
            self.refused += 1;
            return;
        }
        switch (word) {
            regs.off.pcntr1 => {
                const before = self.ports[index].level();
                const current = (@as(u32, self.ports[index].podr) << half_shift) |
                    @as(u32, self.ports[index].pdr);
                const next = regs.merge(current, lane, width, value);
                self.setDirection(index, @truncate(next), @truncate(regs.merge(0, lane, width, 0xFFFF_FFFF)));
                self.setLatch(index, @truncate((next >> half_shift) & half_mask));
                self.notify(@intCast(index), before, .firmware);
            },
            regs.off.pcntr3 => {
                // POSR sets, PORR clears, in that order, so a word that names
                // the same pin in both halves leaves it clear the way the
                // hardware's clear-dominant pair does. The strobe does not
                // read back, so a narrow store names only its own half and
                // the other half is no set and no clear, not a stale value.
                const before = self.ports[index].level();
                const named = regs.merge(0, lane, width, value);
                const posr: u16 = @truncate(named & half_mask);
                const porr: u16 = @truncate((named >> half_shift) & half_mask);
                var latch = self.ports[index].podr;
                latch |= posr;
                latch &= ~porr;
                self.setLatch(index, latch);
                self.notify(@intCast(index), before, .firmware);
            },
            regs.off.pcntr4 => {
                const cur = (@as(u32, self.ports[index].eorr) << half_shift) | self.ports[index].eosr;
                const next = regs.merge(cur, lane, width, value);
                self.ports[index].eosr = @truncate(next & half_mask);
                self.ports[index].eorr = @truncate((next >> half_shift) & half_mask);
            },
            else => {},
        }
    }

    /// Execute an ELC IOPORT event (`ELC_PORT1..4`): latch EIDR and apply EOSR/EORR.
    pub fn triggerPortEvent(self: *Gpio, port_index: usize) void {
        if (port_index >= port_count) return;
        const before = self.ports[port_index].level();
        self.ports[port_index].eidr = before;
        const next = (self.ports[port_index].podr | self.ports[port_index].eosr) &
            ~self.ports[port_index].eorr;
        self.setLatch(@intCast(port_index), next);
        self.notify(@intCast(port_index), before, .firmware);
    }

    fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
        const self: *Gpio = @ptrCast(@alignCast(context));
        return self.readReg(address, width);
    }

    fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Gpio = @ptrCast(@alignCast(context));
        self.applyWrite(address, width, value);
    }

    pub fn block(self: *Gpio) periph.Block {
        return .{
            .name = "GPIO/PORT",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    /// RA8E1 implements `PORT0..PORT9` (`10` ports at `0x4040_0000..0x4040_013F`,
    /// `R01UH1129EJ0110` section 19.2).
    pub fn blockRa8e1(self: *Gpio) periph.Block {
        return .{
            .name = "GPIO/PORT",
            .base = win_base,
            .size = port_stride * 10,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

/// The address of one PCNTR register, for tests and for anything that wants to
/// poke a port without doing the arithmetic itself.
pub fn regAddress(port: u32, offset: u32) u32 {
    return win_base + port * port_stride + offset;
}

test "a bare port block pulls nothing up; a pulled pin survives reset and release" {
    var gpio = test_Gpio.init();
    try std.testing.expect(!gpio.pinLevel(sw_port, sw1_pin));
    gpio.pullUp(sw_port, sw1_pin);
    try std.testing.expect(gpio.pinLevel(sw_port, sw1_pin));
    gpio.setInput(sw_port, sw1_pin, false);
    gpio.release(sw_port, sw1_pin);
    try std.testing.expect(gpio.pinLevel(sw_port, sw1_pin));
    gpio.reset();
    try std.testing.expect(gpio.pinLevel(sw_port, sw1_pin));
    try std.testing.expect(!gpio.pinLevel(sw_port, sw2_pin));
}

test "a port resets with nothing driven and both switches released" {
    const gpio = pulled();
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(6, test_pcntr1), 4));
    try std.testing.expect(gpio.pinLevel(sw_port, sw1_pin));
    try std.testing.expect(gpio.pinLevel(sw_port, sw2_pin));
    try std.testing.expectEqual(@as(u1, 0), gpio.ledLevel(0));
}

test "PCNTR1 carries the latch in the high half and the direction in the low" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, (@as(u32, 0x0001) << 16) | 0x0001);
    try std.testing.expectEqual(@as(u32, 0x0001_0001), gpio.readReg(test_regAddress(6, test_pcntr1), 4));
    try std.testing.expectEqual(@as(u16, 1), gpio.ports[6].pdr);
    try std.testing.expectEqual(@as(u16, 1), gpio.ports[6].podr);
}

test "an output pin reads its own level back through PCNTR2" {
    var gpio = pulled();
    // P600 as an output, driven high: this is the LED1 blink the sparse file
    // could never answer honestly.
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, (@as(u32, 1) << 16) | 1);
    try std.testing.expectEqual(@as(u32, 1), gpio.readReg(test_regAddress(6, test_pcntr2), 4));
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, (@as(u32, 0) << 16) | 1);
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(6, test_pcntr2), 4));
}

test "an input pin reads what the board drives, not what the latch holds" {
    var gpio = pulled();
    // Latch high but direction input: the pin is not driven by the firmware.
    gpio.applyWrite(test_regAddress(0, test_pcntr1), 4, (@as(u32, 1) << 16) | 0);
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(0, test_pcntr2), 4) & 1);
    gpio.setInput(0, 0, true);
    try std.testing.expectEqual(@as(u32, 1), gpio.readReg(test_regAddress(0, test_pcntr2), 4) & 1);
}

test "pressing a user switch pulls its pin low" {
    var gpio = pulled();
    const sw1 = @as(u32, 1) << sw1_pin;
    try std.testing.expectEqual(sw1, gpio.readReg(test_regAddress(sw_port, test_pcntr2), 4) & sw1);
    gpio.setInput(sw_port, sw1_pin, false);
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(sw_port, test_pcntr2), 4) & sw1);
    try std.testing.expect(!gpio.getInput(sw_port, sw1_pin));
}

test "PCNTR3 sets and clears without touching the rest of the port" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(3, test_pcntr1), 4, (@as(u32, 0x00F0) << 16) | 0xFFFF);
    gpio.applyWrite(test_regAddress(3, test_pcntr3), 4, 0x0003); // POSR: set pins 0,1
    try std.testing.expectEqual(@as(u16, 0x00F3), gpio.ports[3].podr);
    gpio.applyWrite(test_regAddress(3, test_pcntr3), 4, @as(u32, 0x00F0) << 16); // PORR
    try std.testing.expectEqual(@as(u16, 0x0003), gpio.ports[3].podr);
    try std.testing.expectEqual(@as(u16, 0xFFFF), gpio.ports[3].pdr);
}

test "a pin named in both PCNTR3 halves ends clear" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(1, test_pcntr3), 4, (@as(u32, 0x0001) << 16) | 0x0001);
    try std.testing.expectEqual(@as(u16, 0), gpio.ports[1].podr);
}

test "PCNTR3 reads zero, and PCNTR4 is unmodelled" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(2, test_pcntr3), 4, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(2, test_pcntr3), 4));
    gpio.applyWrite(test_regAddress(2, test_pcntr4), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(2, test_pcntr4), 4));
}

test "a blink counts one edge per change, on either write path" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, 1); // P600 output, latch low
    try std.testing.expect(gpio.quiet());
    gpio.applyWrite(test_regAddress(6, test_pcntr3), 4, 1); // POSR high
    gpio.applyWrite(test_regAddress(6, test_pcntr3), 4, @as(u32, 1) << 16); // PORR low
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, (@as(u32, 1) << 16) | 1); // high again
    try std.testing.expectEqual(@as(u32, 3), gpio.ledEdges(0));
    try std.testing.expectEqual(@as(u1, 1), gpio.ledLevel(0));
    try std.testing.expect(!gpio.quiet());
}

test "writing the same latch twice is not an edge" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(3, test_pcntr1), 4, (@as(u32, 1) << (16 + 3)) | (1 << 3));
    gpio.applyWrite(test_regAddress(3, test_pcntr1), 4, (@as(u32, 1) << (16 + 3)) | (1 << 3));
    try std.testing.expectEqual(@as(u32, 1), gpio.ledEdges(1));
}

test "each LED tracks only its own port and pin" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(10, test_pcntr1), 4, (@as(u32, 0xFFFF) << 16) | 0xFFFF);
    try std.testing.expectEqual(@as(u32, 1), gpio.ledEdges(2));
    try std.testing.expectEqual(@as(u32, 0), gpio.ledEdges(0));
    try std.testing.expectEqual(@as(u32, 0), gpio.ledEdges(1));
}

test "the window ends at PORT14 and addresses past it are inert" {
    var gpio = pulled();
    try std.testing.expectEqual(test_win_base + 0x1E0, test_win_base + test_win_span);
    gpio.applyWrite(test_win_base + test_win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_win_base + test_win_span, 4));
}

test "the port block answers on the bus, on both security aliases" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var gpio = pulled();
    try bus.add(gpio.block());

    bus.write(test_regAddress(6, test_pcntr1), 4, (@as(u32, 1) << 16) | 1);
    try std.testing.expectEqual(
        @as(u32, 1),
        bus.read(test_periph.ns_base - test_periph.base + test_regAddress(6, test_pcntr2), 4),
    );
    try std.testing.expectEqual(@as(u32, 0), bus.unmodelledAddresses());
}

test "a halfword store to PODR drives the latch and leaves PDR alone" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, 0x0000_FFFF);
    gpio.applyWrite(test_regAddress(6, regs.off.podr), 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 0x0001_FFFF), gpio.readReg(test_regAddress(6, test_pcntr1), 4));
    try std.testing.expectEqual(@as(u1, 1), gpio.ledLevel(0));
}

test "a halfword read of PODR answers the latch, not zero" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(3, test_pcntr1), 4, (@as(u32, 0xBEEF) << 16) | 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0xBEEF), gpio.readReg(test_regAddress(3, regs.off.podr), 2));
    try std.testing.expectEqual(@as(u32, 0xFFFF), gpio.readReg(test_regAddress(3, regs.off.pdr), 2));
}

test "a halfword store to PDR leaves the latch above it alone" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, (@as(u32, 0x0001) << 16) | 0x0001);
    gpio.applyWrite(test_regAddress(6, regs.off.pdr), 2, 0x00FF);
    try std.testing.expectEqual(@as(u32, 0x0001_00FF), gpio.readReg(test_regAddress(6, test_pcntr1), 4));
    try std.testing.expectEqual(@as(u32, 1), gpio.ledEdges(0));
}

test "a byte store names one lane of the latch" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(10, test_pcntr1), 4, 0x0000_FFFF);
    gpio.applyWrite(test_regAddress(10, regs.off.podr + 1), 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0xFF00_FFFF), gpio.readReg(test_regAddress(10, test_pcntr1), 4));
}

test "a halfword read of PIDR answers the live level" {
    var gpio = pulled();
    try std.testing.expectEqual(
        @as(u32, (@as(u32, 1) << sw1_pin) | (@as(u32, 1) << sw2_pin)),
        gpio.readReg(test_regAddress(sw_port, regs.off.pidr), 2),
    );
}

test "a store into PCNTR2 is refused, at any width and either half" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr2), 4, 0xFFFF_FFFF);
    gpio.applyWrite(test_regAddress(6, regs.off.eidr), 2, 0xFFFF);
    gpio.applyWrite(test_regAddress(6, regs.off.pidr), 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 3), gpio.refusedStores());
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(6, test_pcntr2), 4));
}

test "a halfword store to PORR clears without the other half clearing everything" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, (@as(u32, 0x0003) << 16) | 0x0003);
    gpio.applyWrite(test_regAddress(6, regs.off.porr), 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 0x0002_0003), gpio.readReg(test_regAddress(6, test_pcntr1), 4));
}

test "a halfword store to POSR sets without clearing" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr1), 4, (@as(u32, 0x0002) << 16) | 0x0003);
    gpio.applyWrite(test_regAddress(6, regs.off.posr), 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 0x0003_0003), gpio.readReg(test_regAddress(6, test_pcntr1), 4));
}

test "a store into PCNTR4 is taken and forgotten, not refused" {
    var gpio = pulled();
    gpio.applyWrite(test_regAddress(6, test_pcntr4), 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), gpio.refusedStores());
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(6, test_pcntr4), 4));
}

const Observe = struct {
    count: u32 = 0,
    port: u8 = 0,

    fn changed(context: *anyopaque, gpio: *test_Gpio, port: u8) void {
        _ = gpio;
        const self: *Observe = @ptrCast(@alignCast(context));
        self.count += 1;
        self.port = port;
    }
};

test "port output changes notify all registered observers without clobbering" {
    var gpio = pulled();
    var first = Observe{};
    var second = Observe{};
    try gpio.observe(&first, Observe.changed);
    try gpio.addObserver(&second, Observe.changed);
    gpio.applyWrite(test_regAddress(8, test_pcntr1), 4, (@as(u32, 1) << 20) | 0x10);
    try std.testing.expectEqual(@as(u32, 1), first.count);
    try std.testing.expectEqual(@as(u32, 1), second.count);
    try std.testing.expectEqual(@as(u8, 8), first.port);
    try std.testing.expect(gpio.removeObserver(&first, Observe.changed));
    gpio.applyWrite(test_regAddress(8, test_pcntr3), 4, 0x10);
    try std.testing.expectEqual(@as(u32, 1), first.count);
    try std.testing.expectEqual(@as(u32, 2), second.count);
}

test "input-only pads refuse output direction through PCNTR1" {
    var gpio = test_Gpio.init();
    const reserved: u16 = (1 << 0) | (1 << 14) | (1 << 15);
    gpio.applyWrite(test_regAddress(2, test_pcntr1), 4, (@as(u32, reserved) << 16) | reserved);
    try std.testing.expectEqual(@as(u16, 0), gpio.ports[2].pdr);
    try std.testing.expectEqual(@as(u32, 0), gpio.readReg(test_regAddress(2, test_pcntr2), 4));
    gpio.setInput(2, 0, true);
    try std.testing.expect(gpio.pinLevel(2, 0));
}

test "GPIO masks only unsupported directions and counts one refusal per store" {
    var gpio = test_Gpio.init();
    const at = test_regAddress(2, test_pcntr1);
    gpio.applyWrite(at, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u16, 0x3FFE), gpio.ports[2].pdr);
    try std.testing.expectEqual(@as(u32, 1), gpio.direction_refused);
    gpio.applyWrite(at, 1, 3);
    try std.testing.expectEqual(@as(u16, 0x3F02), gpio.ports[2].pdr);
    gpio.applyWrite(at + 1, 1, 0xC0);
    try std.testing.expectEqual(@as(u16, 2), gpio.ports[2].pdr);
    try std.testing.expectEqual(@as(u32, 3), gpio.direction_refused);
    gpio.applyWrite(at + 2, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 3), gpio.direction_refused);
    try std.testing.expectEqual(@as(u32, 2), gpio.readReg(test_regAddress(2, test_pcntr2), 4));
    gpio.applyWrite(at, 1, 2);
    try std.testing.expectEqual(@as(u32, 3), gpio.direction_refused);
    try std.testing.expectEqual(@as(u32, 0), gpio.refusedStores());
    gpio.reset();
    try std.testing.expectEqual(@as(u32, 0), gpio.direction_refused);
    try std.testing.expectEqual(@as(u16, 0), gpio.ports[2].pdr);
}

test {
    _ = capabilities;
    _ = observers_mod;
    _ = pins;
    _ = regs;
}

const test_periph = chip_root.periph.registry;

const mod = @This();

const test_Gpio = mod.Gpio;

const test_pcntr1 = mod.pcntr1;

const test_pcntr2 = mod.pcntr2;

const test_pcntr3 = mod.pcntr3;

const test_pcntr4 = mod.pcntr4;

const test_regAddress = mod.regAddress;

/// The EK-RA8D2 switch pins (SW1 = P009, SW2 = P008), which the board pulls
/// high; the chip model knows them only through pullUp.
const sw_port: u8 = 0;

const sw1_pin: u4 = 9;

const sw2_pin: u4 = 8;

const test_win_base = mod.win_base;

const test_win_span = mod.win_span;

/// A port block wired as the board wires it: both switch pins pulled high.
fn pulled() test_Gpio {
    var gpio = test_Gpio.init();
    gpio.pullUp(sw_port, sw1_pin);
    gpio.pullUp(sw_port, sw2_pin);
    return gpio;
}
