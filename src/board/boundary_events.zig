//! Boundary event draining, NMI delivery, pin-edge deduplication, and DMAC
//! DELSR triggering (RA8EMU-1591, RA8EMU-1589).
const chip = @import("ra8_chip");

const Board = @import("board.zig").Board;
const boundary = @import("boundary.zig");

const Guest = chip.core.cpu.memory.guest.Guest;
const nmi = chip.periph.icu.nmi;
const pin_irq = chip.periph.icu.pin_irq;

/// Host switch edges and direct `gpio.Gpio.setInput()` edges reach the event
/// path through pins whose `PmnPFS.ISEL` is set and whose `IRQCR` sense matches.
/// Deduplicates edges pushed to both `touch_input.edges` and `pins.irq_edges`
/// in the same boundary (e.g. `user_switch.set()`).
pub fn raisePinEdges(self: *Board, core: Guest) !void {
    var seen = PinEdgeSeen{};
    for (self.touch_input.edges.take()) |edge| {
        seen.record(edge);
        try firePinEdge(self, core, edge);
    }
    for (self.pins.takeIrqEdges()) |edge| {
        if (seen.consumeDup(edge)) continue;
        try firePinEdge(self, core, edge);
    }
}

const PinEdgeSeen = struct {
    fall: u32 = 0,
    rise: u32 = 0,

    fn record(self: *PinEdgeSeen, edge: pin_irq.Edge) void {
        if (edge.channel >= 32) return;
        const mask = @as(u32, 1) << @intCast(edge.channel);
        if (edge.falling) self.fall |= mask else self.rise |= mask;
    }

    fn consumeDup(self: *PinEdgeSeen, edge: pin_irq.Edge) bool {
        if (edge.channel >= 32) return false;
        const mask = @as(u32, 1) << @intCast(edge.channel);
        const bits = if (edge.falling) &self.fall else &self.rise;
        if (bits.* & mask == 0) return false;
        bits.* &= ~mask;
        return true;
    }
};

fn firePinEdge(self: *Board, core: Guest, edge: pin_irq.Edge) !void {
    if (pin_irq.fires(&self.pinfunc, &self.events.pins, edge)) {
        try boundary.raise(self, core, pin_irq.eventOf(edge));
    }
}

/// Drain every peripheral's pending ICU events for this boundary.
/// DMAC0/DMAC1 are drained last so transfers triggered via DELSR during this
/// boundary can deliver their completion interrupts in the same boundary.
pub fn drainEvents(self: *Board, core: Guest, mode: chip.core.machine.memory.PeripheralSet) !void {
    try drain(self, core, self.serial.dueEvents());
    try drain(self, core, self.lowpower.dueEvents());
    try drain(self, core, self.can.dueEvents());
    try drain(self, core, self.clock.dueEvents());
    try drain(self, core, self.interval.dueEvents());
    try drain(self, core, self.pwm.dueEvents());
    try drain(self, core, self.adc.dueEvents());
    try drain(self, core, self.shutoff.dueEvents());
    try drain(self, core, self.usb.dueEvents());
    try drain(self, core, self.spi.dueEvents());
    try drain(self, core, self.wire.controller.dueEvents());
    try drain(self, core, self.audio.dueEvents());
    try drain(self, core, self.dataops.dueEvents());
    try drain(self, core, self.accuracy.dueEvents());
    try drain(self, core, self.capture.dueEvents());
    try drain(self, core, self.links.takeEvents());
    if (mode == .ra8_dual) {
        try drain(self, core, self.wire.touchline.dueEvents());
        try drain(self, core, self.card.dueEvents());
        try drain(self, core, self.display.dueEvents());
        try drain(self, core, self.raster.dueEvents());
        try drain(self, core, self.mailbox.dueEvents());
        try drain(self, core, self.npu.dueEvents());
    }
    try drain(self, core, self.dma.dueEvents());
    if (mode == .ra8_dual) try drain(self, core, self.dma1.dueEvents());
}

fn drain(self: *Board, core: Guest, events: anytype) !void {
    for (events.constSlice()) |event| {
        try boundary.raise(self, core, event);
    }
}

/// Latch NMI sources into `ICU.NMISR`, and when enabled in `ICU.NMIER`, assert
/// `SCB.ICSR.NMIPENDSET` on the target core.
pub fn drainNmi(self: *Board, core: Guest, mode: chip.core.machine.memory.PeripheralSet) !void {
    var mask0: u32 = 0;
    if (self.watchdog.takeNmi()) mask0 |= nmi.bit.wdt;
    if (self.heartbeat.takeNmi()) mask0 |= nmi.bit.iwdt;
    mask0 |= self.monitors.takeNmiMask();
    if (self.ecc.takeNmi()) mask0 |= nmi.bit.sram_ecc;
    if (mode == .ra8_dual and self.mailbox.locks.takeNmi(0)) mask0 |= nmi.bit.ipc;
    if (mask0 != 0 and self.events.nmi.raiseFor(.cpu0, mask0)) {
        try nmi.pendNmi(&core);
    }
    if (mode != .ra8_dual) return;
    if (self.mailbox.locks.takeNmi(1)) {
        if (self.cpu1) |second| {
            if (self.events.nmi.raiseFor(.cpu1, nmi.bit.ipc)) {
                try nmi.pendNmi(&second);
            }
        }
    }
}

/// Match `event` against `ICU.DELSR0..7` (CPU0 and, on dual-core, CPU1) and
/// trigger armed DMAC channels respecting `DMAST.DMST` and `DMCNT.DTE`.
pub fn triggerDmac(self: *Board, event: u16) void {
    if (self.dma_module.started()) {
        if (self.events.delsr.channelFor(.cpu0, event)) |ch| {
            if (self.dma.channels[ch].armed()) {
                self.events.delsr.noteTrigger(.cpu0, ch);
                self.dma.request(ch, false);
            }
        }
    }
    if (!self.desc().hasSecond() or !self.dma1_module.started()) return;
    if (self.events.delsr.channelFor(.cpu1, event)) |ch| {
        if (self.dma1.channels[ch].armed()) {
            if (self.cpu1) |second| self.dma1.memory = second.asInitiator(.dmac);
            self.events.delsr.noteTrigger(.cpu1, ch);
            self.dma1.request(ch, false);
        }
    }
}

/// Issuer-banked DMAST window at `0x4000_A800`: routes CPU0 to `dma_module`
/// and CPU1 (on dual-core parts) to `dma1_module`, keeping `dma_bank.Bank` free
/// of wiring pointers.
pub fn dmaModuleBlock(self: *Board) chip.periph.registry.Block {
    const raw = self.dma_module.block();
    return .{
        .name = raw.name,
        .base = raw.base,
        .size = raw.size,
        .context = self,
        .readFn = dmaModuleReadThunk,
        .writeFn = dmaModuleWriteThunk,
    };
}

fn dmaModuleTarget(self: *Board) *chip.periph.dma_bank.Bank {
    if (self.desc().hasSecond() and self.bus.issuer == .cpu1) return &self.dma1_module;
    return &self.dma_module;
}

fn dmaModuleReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Board = @ptrCast(@alignCast(context));
    return dmaModuleTarget(self).read(address, width);
}

fn dmaModuleWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Board = @ptrCast(@alignCast(context));
    dmaModuleTarget(self).write(address, width, value);
}
