//! FPB-RA4T1 (`RTK7FPA4T1S00001BE` / `R7FA4T1BB3CFM`) board wiring and
//! boundary tick helpers (`R20UT5524EG0100`; RA8EMU-A-71, RA8EMU-1600).
const std = @import("std");

const board_root = @import("../../root.zig");
const chip = @import("ra8_chip");
const components = @import("ra8_components");

const boundary = board_root.boundary;
const Guest = chip.core.cpu.memory.guest.Guest;
const plug = board_root.plug;
const ra4t1 = chip.vendor.renesas.ra4t1;
const registry = chip.periph.registry;
const reset = chip.periph.reset;
const Board = board_root.board.Board;

/// FPB-RA4T1 v1 user switch & LED pins (`R20UT5524EG0100` Table 2).
/// `S1` is active-low on `P304` (`IRQ9`); `LED1` = `P207`, `LED2` = `P206`.
pub const board_pins = struct {
    pub const s1_port: u8 = 3;
    pub const s1_pin: u4 = 4;
    pub const s1_irq: u4 = 9;
    pub const led1_port: u8 = 2;
    pub const led1_pin: u4 = 7;
    pub const led2_port: u8 = 2;
    pub const led2_pin: u4 = 6;
};

pub const switches = [_]components.user_switch.Switch{
    .{ .name = "s1", .port = board_pins.s1_port, .pin = board_pins.s1_pin, .irq = board_pins.s1_irq },
};

/// Seed erased flash/ROM regions, attach RA4T1 MMIO blocks, plug asks, and bind callbacks.
pub fn attachBlocks(self: *Board, memory: Guest) !void {
    try ra4t1.seedRom(memory);
    try self.ra4t1.attachToBus(&self.bus);
    self.ra4t1.port.setInput(board_pins.s1_port, board_pins.s1_pin, true);
    self.touch_input.switches = &switches;
    self.trace.memory = memory;
    self.ra4t1.bindMemory(memory);
    memory.store.sram_ecc = self.ra4t1.flash_ctrl.sramEccHook();
    try plug.all(self);
    bind(self);
}

/// Bind RA4T1 internal guard pointers (`PRCR.PRC4`), `SCI9` serial forwarding,
/// `Store` memory handles, and live `PSCU` IDAU callbacks onto `self`.
pub fn bind(self: *Board) void {
    self.ra4t1.bindSelf();
    self.ra4t1.bindIrq();
    self.ra4t1.sci.tx_sink = .{ .context = self, .onByteFn = forwardSciTx };
    self.idau.custom = self.ra4t1.pscu.callback();
    if (self.cpu0) |mem| {
        self.ra4t1.bindMemory(mem);
        self.trace.memory = mem;
        mem.store.sram_ecc = self.ra4t1.flash_ctrl.sramEccHook();
    }
}

/// Drive FPB-RA4T1 active-low user switch `S1` (`P304` / `IRQ9`) and enqueue pin IRQ if matched.
pub fn setSwitchS1(self: *Board, pressed: bool) void {
    const level = !pressed;
    self.ra4t1.port.setInput(board_pins.s1_port, board_pins.s1_pin, level);
    if (self.ra4t1.icu.evaluatePinEdge(board_pins.s1_irq, level)) |event_no| {
        self.ra4t1.timers.due.push(event_no);
    }
}

/// True when `LED1` (`P207`) is driven high.
pub fn led1On(self: *const Board) bool {
    return (self.ra4t1.port.pidrOf(board_pins.led1_port) & (@as(u16, 1) << board_pins.led1_pin)) != 0;
}

/// True when `LED2` (`P206`) is driven high.
pub fn led2On(self: *const Board) bool {
    return (self.ra4t1.port.pidrOf(board_pins.led2_port) & (@as(u16, 1) << board_pins.led2_pin)) != 0;
}

/// Advance RA4T1 clocks, timers, watchdogs, RTT trace, console RX, reset causes, and events.
pub fn tick(self: *Board, core: Guest, instructions: u32, issuer: registry.Issuer) !void {
    if (self.event_sink) |sink| sink.observeFn(sink.context, issuer, self.time.base.now(), boundary.observation(self));
    const before_ns = self.time.base.now();
    self.time.base.setRate(self.ra4t1.sysc.iclkHz());
    self.time.base.advance(instructions);
    const elapsed_ns = self.time.base.now() - before_ns;

    self.ra4t1.timers.tick(elapsed_ns, self.ra4t1.sysc.pclkdHz(), self.ra4t1.sysc.pclkbHz());
    self.ra4t1.wdt.tickFor(elapsed_ns);
    self.ra4t1.iwdt.tickFor(elapsed_ns);
    self.trace.tick();
    var rx = self.ra4t1.sci.consoleRx();
    self.console_input.pollPush(&rx);

    boundary.notifyFrameTaps(self);
    try takeResetRequests(self, core, issuer);
    // CustomPart tick & pin-edge hook slot (coordinated with w-custompart-snap).
    try drainEvents(self, core);
    try self.ra4t1.icu.pendNmi(&core);
    try boundary.irqSource(self, .cpu0).repend(&core, self.desc().primary().scs.irq_lines);
    if (self.reboot) |pending| if (pending.requested) boundary.clearIrqLatches(self);
    if (self.run_hook) |hook| hook.boundaryFn(hook.context, self.time.base.now());
}

fn takeResetRequests(self: *Board, core: Guest, issuer: registry.Issuer) !void {
    if (self.ra4t1.wdt.reset_requested) {
        self.ra4t1.wdt.reset_requested = false;
        recordAndReset(self, .watchdog, issuer);
    }
    if (self.ra4t1.iwdt.reset_requested) {
        self.ra4t1.iwdt.reset_requested = false;
        recordAndReset(self, .iwdt, issuer);
    }
    try self.clears.apply(core);
    try self.regions.poll(core);
    if (try self.control.poll(core)) {
        recordAndReset(self, .software, issuer);
    }
}

fn recordAndReset(self: *Board, source: reset.Source, issuer: registry.Issuer) void {
    self.ra4t1.sysc.recordReset(source);
    if (self.run_hook) |hook| {
        switch (source) {
            .watchdog, .watchdog1 => hook.resetFn(hook.context, .watchdog, self.time.base.now()),
            .iwdt => hook.resetFn(hook.context, .iwdt, self.time.base.now()),
            .software => {},
        }
    }
    boundary.resetForFrom(self, source, issuer);
}

fn drainEvents(self: *Board, core: Guest) !void {
    var extra: ra4t1.events.Due = .{};
    self.ra4t1.pollStatusEvents(&extra);
    try dispatchSlice(self, core, self.ra4t1.sci.takeEvents().slice());
    try dispatchSlice(self, core, self.ra4t1.timers.takeEvents().slice());
    try dispatchSlice(self, core, self.ra4t1.adc120.takeEvents().slice());
    try dispatchSlice(self, core, self.ra4t1.spi.takeEvents().slice());
    try dispatchSlice(self, core, self.ra4t1.elc.takeEvents().slice());
    try dispatchSlice(self, core, self.ra4t1.doc.takeEvents().slice());
    try dispatchSlice(self, core, self.ra4t1.flash_ctrl.takeEvents().slice());
    try dispatchSlice(self, core, extra.slice());
    try drainSharedEvents(self, core);
}

fn drainSharedEvents(self: *Board, core: Guest) !void {
    const can_due = self.ra4t1.canfd.dueEvents();
    for (can_due.constSlice()) |_| {
        try dispatchEvent(self, core, ra4t1.events.id.can_rxf);
    }
    const dma_due = self.ra4t1.dmac.dueEvents();
    for (dma_due.constSlice()) |ev| {
        try dispatchEvent(self, core, ra4t1.events.translateDmac(ev));
    }
}

fn dispatchSlice(self: *Board, core: Guest, list: []const u16) !void {
    for (list) |event_no| {
        try dispatchEvent(self, core, event_no);
    }
}

fn dispatchEvent(self: *Board, core: Guest, event_no: u16) !void {
    self.ra4t1.applyElcLinks(event_no);
    self.ra4t1.triggerDmacForEvent(event_no);
    if (ra4t1.dtc_exec.activate(&self.ra4t1.dtc, core.asInitiator(.dtc0), &self.ra4t1.icu, event_no)) |moved| {
        if (!moved.interrupt) return;
    }
    const lines = self.desc().primary().scs.irq_lines;
    try boundary.irqSource(self, .cpu0).raise(&core, lines, event_no);
}

fn forwardSciTx(context: *anyopaque, sci_index: u4, byte: u8) void {
    const self: *Board = @ptrCast(@alignCast(context));
    if (sci_index < self.serial.channels.len) {
        self.serial.channels[sci_index].transmitted +%= 1;
    }
    if (sci_index == 9) self.serial.line.feed(byte);
    if (self.serial.tap) |hook| hook.sent(hook.ctx, sci_index, byte);
}

test "fpb_ra4t1 attachBlocks wires bus, IDAU, ROM defaults, SCI9 TX/RX console, S1/LEDs, and soft reset" {
    const catalog = chip.core.machine.catalog;
    const cpu0_store = board_root.cpu0_store;
    const memmap = chip.core.memmap;
    const reboot = chip.core.reboot;
    const sau_attr = chip.periph.sau.attribution;
    const scb = chip.periph.scb;
    const Store = chip.core.cpu.memory.store.Store;

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.ra4t1;

    var store: cpu0_store.Cpu0 = .{};
    defer store.close();
    store.store = try Store.initFor(null, catalog.ra4t1.memory);
    try attachBlocks(board, store.own());

    var pnr: [16]u8 = undefined;
    try store.own().read(0x0100_80F0, &pnr);
    try std.testing.expectEqualStrings("R7FA4T1BB3CFM   ", &pnr);
    try std.testing.expectEqual(sau_attr.State.secure, board.idau.answer(0x0000_0000).state);

    // SCI9 TX console forwarding & console_input RX poll.
    board.bus.write(0x4008_4004, 4, ~ra4t1.mstp.bit.sci9);
    board.bus.write(0x4011_8902, 1, 0x30); // TE | RE
    board.bus.write(0x4011_8903, 1, 'O');
    board.bus.write(0x4011_8903, 1, 'K');
    board.bus.write(0x4011_8903, 1, '\n');
    try std.testing.expectEqualStrings("OK", board.serial.line.slice());

    board.console_input.reply = .{ .prompt = ">", .text = "hi", .due = true };
    try tick(board, store.own(), 1000, .cpu0);
    try std.testing.expect(board.time.base.now() > 0);
    try std.testing.expectEqual(@as(u64, 3), board.ra4t1.sci.channels[1].rx_count);

    // S1 (P304 active-low) and LED1 (P207).
    try std.testing.expect((board.ra4t1.port.pidrOf(3) & (1 << 4)) != 0);
    setSwitchS1(board, true);
    try std.testing.expect((board.ra4t1.port.pidrOf(3) & (1 << 4)) == 0);
    try std.testing.expect(!led1On(board));
    board.bus.write(0x4008_0040, 4, (@as(u32, 1 << 7) << 16) | (1 << 7));
    try std.testing.expect(led1On(board));

    // SEGGER RTT automatic discovery from RA4T1 SRAM0 (0x2000_0000) without manual found hint.
    const rtt_cb: u32 = 0x2000_0400;
    const rtt_up: u32 = 0x2000_0500;
    const rtt_down: u32 = 0x2000_0580;
    const guest = store.own();
    try guest.write(rtt_cb, "SEGGER RTT\x00\x00\x00\x00\x00\x00");
    try guest.writeWord(rtt_cb + 16, 1);
    try guest.writeWord(rtt_cb + 20, 1);
    try guest.writeWord(rtt_cb + 28, rtt_up);
    try guest.writeWord(rtt_cb + 32, 32);
    try guest.write(rtt_up, "ra4\n");
    try guest.writeWord(rtt_cb + 36, 4);
    try guest.writeWord(rtt_cb + 40, 0);
    try guest.writeWord(rtt_cb + 52, rtt_down);
    try guest.writeWord(rtt_cb + 56, 32);
    try guest.writeWord(rtt_cb + 60, 0);
    try guest.writeWord(rtt_cb + 64, 0);
    // Previous tick backed off next_scan to 3; advance two ticks so scan fires.
    try tick(board, guest, 100, .cpu0);
    try tick(board, guest, 100, .cpu0);
    try std.testing.expectEqual(@as(?u32, rtt_cb), board.trace.found);
    try std.testing.expectEqualStrings("ra4", board.trace.line.slice());
    try std.testing.expectEqual(@as(usize, 2), board.trace.pushDown(0, "go"));
    try std.testing.expectEqual(@as(u32, 2), try guest.readWord(rtt_cb + 60));

    // Soft reset updates ra4t1.sysc.rstsr1.SWRF.
    var pending = reboot.Reboot{ .vector_base = 0 };
    board.reboot = &pending;
    try store.own().writeWord(memmap.scb.aircr, (scb.key.write << scb.key.shift) | scb.field.sysresetreq);
    try tick(board, store.own(), 100, .cpu0);
    try std.testing.expect(pending.requested);
    try std.testing.expect((board.ra4t1.sysc.rstsr1 & ra4t1.sysc.rstsr1_bit.swrf) != 0);
}
