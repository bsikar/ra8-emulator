//! Himax HX6538 (Seeed Grove Vision AI V2) board attachment, peripheral ticking,
//! `plug.all` endpoint routing, SCU clock/power gating, and direct IRQ delivery.
const std = @import("std");

const Board = @import("../../board.zig").Board;
const board_snap = @import("../../snapshot/board.zig");
const board_wiring = @import("../../wiring.zig");
const catalog = @import("ra8_chip").core.machine.catalog;
const comp_catalog = @import("ra8_components").catalog;
const endpoint = @import("ra8_components").endpoint;
const file = @import("ra8_snapshot").file;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const hx_periph = @import("ra8_chip").vendor.himax.hx6538;
const irq_source = @import("ra8_chip").periph.irq_source;
const Machine = @import("ra8_chip").core.machine.Machine;
const npu_mod = @import("ra8_chip").periph.npu;
const plug = @import("../../plug.zig");
const registry = @import("ra8_chip").periph.registry;
const request = @import("ra8_components").request;
const sci_input = @import("ra8_chip").periph.sci.input;
const sci_line = @import("ra8_chip").periph.sci.line;
const second_core = @import("ra8_chip").core.second.core;
const second_wiring = @import("ra8_chip").core.second.wiring;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const timebase = @import("ra8_chip").periph.timebase;

pub const timer_hz: u64 = 24_000_000;
const npu_hz: u64 = 400_000_000;

pub const State = struct {
    periph: hx_periph.Periph = .{},
    direct_irqs: [2]irq_source.DirectLines = @splat(.{}),
    timer_rem: u64 = 0,

    pub fn seed(self: *State, line: *sci_line.Line) void {
        self.* = .{};
        self.periph.uarts.channels[0].console = line;
        for (&self.direct_irqs) |*lines| {
            configureLines(lines);
        }
    }

    pub fn release(self: *const State) second_wiring.Release {
        return .{
            .context = &self.periph.scu,
            .runningFn = scuRunningThunk,
            .initvtorFn = scuInitVtorThunk,
        };
    }

    pub fn reset(self: *State) void {
        self.periph.scu.cm55s_state = 0;
        self.periph.scu.cm55s_cpuwait = 1;
        for (&self.direct_irqs) |*lines| {
            lines.irqSource().clearLatches();
        }
    }

    pub fn wireCpu1(self: *const State, machine: *const Machine, wiring: *second_wiring.Wiring) void {
        wiring.clock_ratio = .{ .num = machine.cpu1_hz, .den = machine.cpu0_hz };
        wiring.custom_release = self.release();
        wiring.initial_hold = true;
        wiring.hold_while_gated = true;
    }
};

fn configureLines(lines: *irq_source.DirectLines) void {
    lines.setLevelTriggered(hx_periph.irqs.mailbox, true);
    lines.setLevelTriggered(hx_periph.irqs.ethos_u55, true);
    for (hx_periph.timer.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    for (hx_periph.uart.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    for (hx_periph.gpio.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    for (hx_periph.dw_i2c.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    for (hx_periph.dw_spi.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    configureAuxLines(lines);
}

fn configureAuxLines(lines: *irq_source.DirectLines) void {
    for (hx_periph.wdt.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    for (hx_periph.rtc.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    for (hx_periph.udma.irqs) |t| {
        lines.setLevelTriggered(t.err, true);
        lines.setLevelTriggered(t.tc, true);
        lines.setLevelTriggered(t.intr, true);
    }
    lines.setLevelTriggered(hx_periph.sensor_dp.irqs.vsync_out, true);
    lines.setLevelTriggered(hx_periph.sensor_dp.irqs.wdma1, true);
    lines.setLevelTriggered(hx_periph.sensor_dp.irqs.wdma2, true);
    lines.setLevelTriggered(hx_periph.sensor_dp.irqs.wdma3, true);
    lines.setLevelTriggered(hx_periph.sensor_dp.irqs.rdma, true);
}

pub fn attachBlocks(self: *State, npu: *npu_mod.Npu, memory: Guest, bus: *registry.Bus) !void {
    try bus.add(self.periph.scu.aonBlock());
    try bus.add(self.periph.scu.sbBlock());
    try bus.add(self.periph.scu.lscBlock());
    try bus.add(self.periph.mailbox.block());
    for (&self.periph.uarts.channels, 0..) |*ch, idx| {
        try bus.add(ch.block(idx));
    }
    for (&self.periph.timers.channels, 0..) |*ch, idx| {
        try bus.add(ch.block(idx));
    }
    try attachIoBlocks(self, memory, bus);
    npu.* = npu_mod.Npu.initAt(hx_periph.ethos_u55_base, npu_mod.config_u55_64);
    npu.memory = memory.asInitiator(.ethos_u55);
    npu.power_gate = .{ .context = &self.periph.scu, .enabledFn = scuU55RunningThunk };
    try bus.add(npu.block());
}

fn attachIoBlocks(self: *State, memory: Guest, bus: *registry.Bus) !void {
    for (&self.periph.gpio.ports, 0..) |*p, idx| {
        try bus.add(p.block(idx));
    }
    for (&self.periph.i2c.channels, 0..) |*ch, idx| {
        try bus.add(ch.block(idx));
    }
    for (&self.periph.spi.channels, 0..) |*ch, idx| {
        try bus.add(ch.block(idx));
    }
    self.periph.sensor.memory = memory.asInitiator(.ceu);
    try bus.add(self.periph.sensor.dpBlock());
    try bus.add(self.periph.sensor.ctrlBlock());
    for (&self.periph.wdt.channels, 0..) |*ch, idx| {
        try bus.add(ch.block(idx));
    }
    for (&self.periph.rtc.channels, 0..) |*ch, idx| {
        try bus.add(ch.block(idx));
    }
    self.periph.udma.bindMemory(memory.asInitiator(.dmac));
    for (&self.periph.udma.controllers, 0..) |*c, idx| {
        try bus.add(c.block(idx));
    }
}

/// Attach all HX6538 blocks, bind the board camera frame source + OV5640 SCCB sensor,
/// and apply any `--attach` requests through `plug.all`.
pub fn attachBoard(board: *Board, memory: Guest) !void {
    try attachBlocks(&board.hx, &board.npu, memory, &board.bus);
    board.hx.periph.sensor.source_ptr = &board.capture.source;
    board.hx.periph.sensor.clock = &board.time.base;
    if (board.custom_part == null) {
        try board.hx.periph.i2c.channels[0].attachDevice(board.wire.sensor.device());
    }
    try plug.all(board);
}

/// Route a `--attach` catalog device to its HX6538 bus or pin controller.
pub fn plugOne(board: *Board, device: comp_catalog.Device, at: endpoint.Endpoint) !void {
    return switch (device) {
        .i2c => |part| plugI2c(board, part, at),
        .spi => |part| plugSpi(board, part, at),
        .uart => |part| plugUart(board, part, at),
        .gpio => |part| plugGpio(board, part, at),
    };
}

fn plugI2c(board: *Board, part: anytype, at: endpoint.Endpoint) !void {
    if (at != .i2c) return comp_catalog.Error.WrongEndpoint;
    const ch: usize = if (at.i2c.line == .riic) 0 else 1;
    try board.hx.periph.i2c.channels[ch].attachDevice(part);
}

fn plugSpi(board: *Board, part: anytype, at: endpoint.Endpoint) !void {
    if (at != .spi or at.spi.channel >= hx_periph.dw_spi.channel_count) return comp_catalog.Error.WrongEndpoint;
    const unit = &board.hx.periph.spi.channels[at.spi.channel];
    if (unit.device != null) return plug.Error.ChannelTaken;
    unit.device = part;
}

fn plugUart(board: *Board, part: anytype, at: endpoint.Endpoint) !void {
    if (at != .uart or at.uart.channel >= board.serial.channels.len) return comp_catalog.Error.WrongEndpoint;
    const unit = &board.serial.channels[at.uart.channel];
    if (unit.device != null) return plug.Error.ChannelTaken;
    part.connect(&board.pins);
    board.serial.attachDevice(at.uart.channel, part);
}

fn plugGpio(board: *Board, part: anytype, at: endpoint.Endpoint) !void {
    if (at != .gpio) return comp_catalog.Error.WrongEndpoint;
    try board.pins.wired.attach(&board.pins, at.gpio.port, at.gpio.pin, part);
    if (at.gpio.port < hx_periph.gpio.group_count) {
        const level = board.pins.pinLevel(at.gpio.port, at.gpio.pin);
        board.hx.periph.gpio.setInput(at.gpio.port, at.gpio.pin, level);
    }
}

pub fn tick(
    self: *State,
    npu: *npu_mod.Npu,
    time_base: *timebase.TimeBase,
    console_input: *sci_input.Input,
    core0: Guest,
    core1: ?Guest,
    irq0_lines: u16,
    irq1_lines: u16,
    before_ns: u64,
) !void {
    const elapsed_ns = time_base.now() -| before_ns;
    const scaled: u128 = @as(u128, elapsed_ns) * timer_hz + self.timer_rem;
    self.timer_rem = @intCast(scaled % timebase.ns_per_s);
    const ticks: u64 = @intCast(scaled / timebase.ns_per_s);
    self.periph.timers.tickMasked(ticks, self.periph.scu.timerClockMask());
    self.periph.wdt.tick(ticks);
    self.periph.rtc.tickNs(elapsed_ns);
    const npu_cycles: u64 = @intCast((@as(u128, elapsed_ns) * npu_hz) / timebase.ns_per_s);
    npu.tick(npu_cycles);
    console_input.pollPush(&self.periph.uarts.channels[0]);
    try syncLine(&self.direct_irqs[0], core0, irq0_lines, hx_periph.irqs.mailbox, self.periph.mailbox.pendingM());
    if (core1) |second| {
        try syncLine(&self.direct_irqs[1], second, irq1_lines, hx_periph.irqs.mailbox, self.periph.mailbox.pendingS());
    }
    try syncSharedIrqs(self, npu, core0, core1, irq0_lines, irq1_lines);
}

fn syncBoth(
    self: *State,
    core0: Guest,
    core1: ?Guest,
    irq0_lines: u16,
    irq1_lines: u16,
    line: u16,
    asserted: bool,
) !void {
    try syncLine(&self.direct_irqs[0], core0, irq0_lines, line, asserted);
    if (core1) |second| {
        try syncLine(&self.direct_irqs[1], second, irq1_lines, line, asserted);
    }
}

fn syncSharedIrqs(
    self: *State,
    npu: *const npu_mod.Npu,
    core0: Guest,
    core1: ?Guest,
    irq0_lines: u16,
    irq1_lines: u16,
) !void {
    const npu_irq = (npu.state & npu_mod.field.status_irq) != 0;
    try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.irqs.ethos_u55, npu_irq);
    for (&self.periph.timers.channels, 0..) |*ch, idx| {
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.timer.irqs[idx], ch.irqAsserted());
    }
    for (&self.periph.uarts.channels, 0..) |*ch, idx| {
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.uart.irqs[idx], ch.irqAsserted());
    }
    try syncIoIrqs(self, core0, core1, irq0_lines, irq1_lines);
}

fn syncIoIrqs(self: *State, core0: Guest, core1: ?Guest, irq0_lines: u16, irq1_lines: u16) !void {
    for (&self.periph.gpio.ports, 0..) |*p, idx| {
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.gpio.irqs[idx], p.irqAsserted());
    }
    for (&self.periph.i2c.channels, 0..) |*ch, idx| {
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.dw_i2c.irqs[idx], ch.irqAsserted());
    }
    for (&self.periph.spi.channels, 0..) |*ch, idx| {
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.dw_spi.irqs[idx], ch.irqAsserted());
    }
    try syncSystemIrqs(self, core0, core1, irq0_lines, irq1_lines);
}

fn syncSystemIrqs(self: *State, core0: Guest, core1: ?Guest, irq0_lines: u16, irq1_lines: u16) !void {
    for (&self.periph.wdt.channels, 0..) |*ch, idx| {
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.wdt.irqs[idx], ch.irqAsserted());
    }
    for (&self.periph.rtc.channels, 0..) |*ch, idx| {
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.rtc.irqs[idx], ch.irqAsserted());
    }
    for (&self.periph.udma.controllers, 0..) |*c, idx| {
        const t = hx_periph.udma.irqs[idx];
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, t.err, c.errIrqAsserted());
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, t.tc, c.tcIrqAsserted());
        try syncBoth(self, core0, core1, irq0_lines, irq1_lines, t.intr, c.intrIrqAsserted());
    }
    const s = &self.periph.sensor;
    try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.sensor_dp.irqs.vsync_out, s.vsyncIrqAsserted());
    try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.sensor_dp.irqs.wdma1, s.wdmaIrqAsserted(0));
    try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.sensor_dp.irqs.wdma2, s.wdmaIrqAsserted(1));
    try syncBoth(self, core0, core1, irq0_lines, irq1_lines, hx_periph.sensor_dp.irqs.wdma3, s.wdmaIrqAsserted(2));
}

fn syncLine(
    lines: *irq_source.DirectLines,
    guest: Guest,
    irq_lines: u16,
    line: u16,
    asserted: bool,
) !void {
    const src = lines.irqSource();
    if (asserted) {
        try src.raise(&guest, irq_lines, line);
    } else {
        src.acknowledge(line);
    }
}

fn scuRunningThunk(context: *const anyopaque) bool {
    const unit: *const hx_periph.scu.Scu = @ptrCast(@alignCast(context));
    return unit.cm55sRunning();
}

fn scuInitVtorThunk(context: *const anyopaque) u32 {
    const unit: *const hx_periph.scu.Scu = @ptrCast(@alignCast(context));
    return unit.cm55s_initsvtor;
}

fn scuU55RunningThunk(context: *const anyopaque) bool {
    const unit: *const hx_periph.scu.Scu = @ptrCast(@alignCast(context));
    return unit.u55Running();
}

test "HX6538 board attaches SCU/Mailbox/UART/Timer and Ethos-U55-64 at 0x4302_0000/0x5302_0000" {
    var store = try Store.initFor(null, catalog.hx6538.memory);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.hx6538;
    try board_wiring.attachBlocks(board, memory);

    try std.testing.expectEqual(@as(u64, 400_000_000), board.time.base.hz);
    try std.testing.expect(board.desc().hasNpu());
    try std.testing.expect(board.bus.count > 0);
    try std.testing.expect(board.bus.count < registry.max_blocks);

    // Ethos-U55-64 is mapped at Secure 0x5302_0000 and Non-secure alias 0x4302_0000.
    try std.testing.expectEqual(@as(?u32, npu_mod.identity), board.bus.tryRead(0x4302_0000, 4));
    try std.testing.expectEqual(@as(?u32, npu_mod.identity), board.bus.tryRead(0x5302_0000, 4));
    try std.testing.expectEqual(@as(?u32, npu_mod.config_u55_64), board.bus.tryRead(0x4302_0028, 4));
    try std.testing.expectEqual(@as(?u32, npu_mod.config_u55_64), board.bus.tryRead(0x5302_0028, 4));
    // Read-only NPU_ID rejects writes; adjacent unmapped apertures still fault.
    try std.testing.expect(board.bus.tryWrite(0x4302_0000, 4, 1));
    try std.testing.expectEqual(@as(u32, 1), board.npu.faked);
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x4302_1000, 4));
    try std.testing.expectEqual(@as(?u32, null), board.bus.tryRead(0x5303_0000, 4));

    // Bit-28 NS/S alias folding on Mailbox and UART0 console output.
    try std.testing.expect(board.bus.tryWrite(0x5400_A100, 4, 0xABCD_1234));
    try std.testing.expectEqual(@as(?u32, 0xABCD_1234), board.bus.tryRead(0x4400_A100, 4));
    for ("uart-ns\n") |b| {
        try std.testing.expect(board.bus.tryWrite(0x4400_3000, 4, b));
    }
    try std.testing.expectEqualStrings("uart-ns", board.serial.line.slice());
}

test "HX6538 Ethos-U55 runs a stand-in job via 0x4302_0000 and asserts/clears IRQ 192" {
    var store = try Store.initFor(null, catalog.hx6538.memory);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.hx6538;
    try board_wiring.attachBlocks(board, memory);

    const stream_at: u32 = 0x2400_1000;
    const src_at: u32 = 0x2400_2000;
    const dst_at: u32 = 0x2400_3000;
    const words = npu_mod.cmd.encode(.{ .op = .copy, .source = 0, .destination = 1, .count = 5, .addend = 0 });
    for (words, 0..) |w, idx| {
        try memory.writeWord(stream_at + @as(u32, @intCast(idx * 4)), w);
    }
    try memory.write(src_at, "hx653");

    try std.testing.expect(board.bus.tryWrite(0x4302_0000 + npu_mod.off.qbase, 4, stream_at));
    try std.testing.expect(board.bus.tryWrite(0x4302_0000 + npu_mod.off.qsize, 4, npu_mod.cmd.header.bytes));
    try std.testing.expect(board.bus.tryWrite(0x4302_0000 + npu_mod.off.basep0, 4, src_at));
    try std.testing.expect(board.bus.tryWrite(0x4302_0000 + npu_mod.off.basep0 + 8, 4, dst_at));
    try std.testing.expect(board.bus.tryWrite(0x4302_0000 + npu_mod.off.command, 4, npu_mod.field.cmd_run));

    var out: [5]u8 = undefined;
    try memory.read(dst_at, &out);
    try std.testing.expectEqualStrings("hx653", &out);
    const status = board.bus.tryRead(0x5302_0000 + npu_mod.off.status, 4).?;
    try std.testing.expect(status & npu_mod.field.status_cmd_end != 0);
    try std.testing.expect(status & npu_mod.field.status_irq != 0);

    try tick(&board.hx, &board.npu, &board.time.base, &board.console_input, memory, null, 224, 0, 0);
    try std.testing.expect(board.hx.direct_irqs[0].irqSource().asserted(hx_periph.irqs.ethos_u55));
    try std.testing.expect(board.bus.tryWrite(0x4302_0000 + npu_mod.off.command, 4, npu_mod.field.cmd_clear_irq));
    try tick(&board.hx, &board.npu, &board.time.base, &board.console_input, memory, null, 224, 0, 0);
    try std.testing.expect(!board.hx.direct_irqs[0].irqSource().asserted(hx_periph.irqs.ethos_u55));
}

test "HX6538 CM55S boots held at 150:400 MHz ratio until SCU INITSVTOR/STATE/CPUWAIT release" {
    var store = try Store.initFor(null, catalog.hx6538.memory);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.hx6538;
    try board_wiring.attachBlocks(board, memory);

    const w = board_wiring.cpu1(board);
    try std.testing.expect(w.initial_hold);
    try std.testing.expect(w.hold_while_gated);
    try std.testing.expect(!w.releaseRunning());

    var state: second_core.State = .{ .wiring = w, .held = true };
    try std.testing.expectEqual(@as(u32, 384), state.turn(1024));
    try std.testing.expect(state.heldInReset(memory));

    // CM55M configures CM55S vector table and releases STATE=1, CPUWAIT=0.
    const initsvtor_addr = hx_periph.scu.aon_base + hx_periph.scu.aon_regs.cm55s_initsvtor;
    try std.testing.expect(board.bus.tryWrite(initsvtor_addr, 4, 0x3402_0000));
    try std.testing.expect(board.bus.tryWrite(hx_periph.scu.aon_base + hx_periph.scu.aon_regs.cm55s_state, 4, 1));
    try std.testing.expect(state.heldInReset(memory));
    try std.testing.expect(board.bus.tryWrite(hx_periph.scu.aon_base + hx_periph.scu.aon_regs.cm55s_cpuwait, 4, 0));

    try std.testing.expect(!state.heldInReset(memory));
    try std.testing.expect(state.unvectored);
    try std.testing.expectEqual(@as(u32, 0x3402_0000), state.vector_base);
}

fn testSaveBoardSnapshot(board: *const Board, out: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&out.writer);
    try board_snap.save(board, &out.writer);
}

test "HX6538 snapshots tag [0xFF, hx6538] and refuse WrongPart across ra8d2 and cortex-m55" {
    var hx_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer hx_bytes.deinit();
    {
        var store = try Store.initFor(null, catalog.hx6538.memory);
        defer store.deinit();
        const board = try std.testing.allocator.create(Board);
        defer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        defer board.deinit();
        board.machine = &catalog.hx6538;
        try board_wiring.attachBlocks(board, .{ .store = &store });
        board.c6.reply = .{0x65};
        try testSaveBoardSnapshot(board, &hx_bytes);
        const part_sec = (try file.Reader.find(hx_bytes.written(), .part)).?;
        try std.testing.expectEqualSlices(u8, &([_]u8{board_snap.named_part_tag} ++ "hx6538".*), part_sec.payload);
    }

    {
        var store = try Store.initFor(null, catalog.hx6538.memory);
        defer store.deinit();
        const board = try std.testing.allocator.create(Board);
        defer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        defer board.deinit();
        board.machine = &catalog.hx6538;
        try board_wiring.attachBlocks(board, .{ .store = &store });
        try board_snap.load(board, hx_bytes.written());
        try std.testing.expectEqual(@as(u8, 0x65), board.c6.reply[0]);
    }

    var d2_bytes = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer d2_bytes.deinit();
    {
        var store = try Store.initFor(null, catalog.ra8d2.memory);
        defer store.deinit();
        const board = try std.testing.allocator.create(Board);
        defer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        defer board.deinit();
        board.part = .ra8d2;
        try board_wiring.attachBlocks(board, .{ .store = &store });
        board.c6.reply = .{0x11};
        try testSaveBoardSnapshot(board, &d2_bytes);
        try std.testing.expectError(error.WrongPart, board_snap.load(board, hx_bytes.written()));
        try std.testing.expectEqual(@as(u8, 0x11), board.c6.reply[0]);
    }

    {
        var store = try Store.initFor(null, catalog.cortex_m55.memory);
        defer store.deinit();
        const board = try std.testing.allocator.create(Board);
        defer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        defer board.deinit();
        board.machine = &catalog.cortex_m55;
        try board_wiring.attachBlocks(board, .{ .store = &store });
        board.c6.reply = .{0x22};
        try std.testing.expectError(error.WrongPart, board_snap.load(board, hx_bytes.written()));
        try std.testing.expectEqual(@as(u8, 0x22), board.c6.reply[0]);
    }

    {
        var store = try Store.initFor(null, catalog.hx6538.memory);
        defer store.deinit();
        const board = try std.testing.allocator.create(Board);
        defer std.testing.allocator.destroy(board);
        board.* = Board.init(std.testing.allocator);
        defer board.deinit();
        board.machine = &catalog.hx6538;
        try board_wiring.attachBlocks(board, .{ .store = &store });
        board.c6.reply = .{0x33};
        try std.testing.expectError(error.WrongPart, board_snap.load(board, d2_bytes.written()));
        try std.testing.expectEqual(@as(u8, 0x33), board.c6.reply[0]);
    }
}

test "HX6538 tick handles large virtual elapsed_ns without u64 overflow" {
    var store = try Store.initFor(null, catalog.hx6538.memory);
    defer store.deinit();
    var line: sci_line.Line = .{};
    var state: State = .{};
    state.seed(&line);
    state.periph.timers.channels[0].reload = 1000;
    state.periph.timers.channels[0].value = 1000;
    state.periph.timers.channels[0].ctrl = hx_periph.timer.ctrl_bits.enable;
    var npu = npu_mod.Npu.initAt(hx_periph.ethos_u55_base, npu_mod.config_u55_64);
    var tb: timebase.TimeBase = .{ .hz = 1_000_000 }; // 1 MHz so 1e9 cycles = 1000s > u64/24MHz
    tb.advance(1_000_000_000);
    var console_in: sci_input.Input = .{};
    try tick(&state, &npu, &tb, &console_in, .{ .store = &store }, null, hx_periph.irqs.lines, 0, 0);
}

test "HX6538 tick saturates elapsed_ns when before_ns exceeds current timebase" {
    var store = try Store.initFor(null, catalog.hx6538.memory);
    defer store.deinit();
    var line: sci_line.Line = .{};
    var state: State = .{};
    state.seed(&line);
    state.periph.timers.channels[0].reload = 100;
    state.periph.timers.channels[0].value = 100;
    state.periph.timers.channels[0].ctrl = hx_periph.timer.ctrl_bits.enable;
    var npu = npu_mod.Npu.initAt(hx_periph.ethos_u55_base, npu_mod.config_u55_64);
    var tb: timebase.TimeBase = .{ .hz = 400_000_000 };
    var console_in: sci_input.Input = .{};
    try tick(&state, &npu, &tb, &console_in, .{ .store = &store }, null, hx_periph.irqs.lines, 0, 5000);
    try std.testing.expectEqual(@as(u32, 100), state.periph.timers.channels[0].value);
}

test "HX6538 SCU gates Timer ticking on timer_clk_en_ctrl and NPU execution on u55_state" {
    var store = try Store.initFor(null, catalog.hx6538.memory);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.hx6538;
    try board_wiring.attachBlocks(board, memory);

    // Disable TIMER0 clock (bit 0) while leaving TIMER1 (bit 1) enabled.
    const tclk_addr = hx_periph.scu.sb_base + hx_periph.scu.sb_regs.timer_clk_en_ctrl;
    try std.testing.expect(board.bus.tryWrite(tclk_addr, 4, 0x0000_0002));
    try std.testing.expect(board.bus.tryWrite(hx_periph.timer.bases[0] + hx_periph.timer.regs.reload, 4, 100));
    try std.testing.expect(board.bus.tryWrite(hx_periph.timer.bases[0] + hx_periph.timer.regs.value, 4, 100));
    try std.testing.expect(board.bus.tryWrite(hx_periph.timer.bases[0] + hx_periph.timer.regs.ctrl, 4, 1));
    try std.testing.expect(board.bus.tryWrite(hx_periph.timer.bases[1] + hx_periph.timer.regs.reload, 4, 100));
    try std.testing.expect(board.bus.tryWrite(hx_periph.timer.bases[1] + hx_periph.timer.regs.value, 4, 100));
    try std.testing.expect(board.bus.tryWrite(hx_periph.timer.bases[1] + hx_periph.timer.regs.ctrl, 4, 1));

    const before = board.time.base.now();
    board.time.base.advance(400); // 1000 ns -> 24 ticks at 24 MHz
    try tick(&board.hx, &board.npu, &board.time.base, &board.console_input, memory, null, 224, 0, before);
    try std.testing.expectEqual(@as(?u32, 100), board.bus.tryRead(hx_periph.timer.bases[0] + hx_periph.timer.regs.value, 4));
    try std.testing.expectEqual(@as(?u32, 76), board.bus.tryRead(hx_periph.timer.bases[1] + hx_periph.timer.regs.value, 4));

    // Hold U55 in reset (u55_state = 0): NPU reports status_reset and ignores cmd_run.
    const u55_state_addr = hx_periph.scu.aon_base + hx_periph.scu.aon_regs.u55_state;
    try std.testing.expect(board.bus.tryWrite(u55_state_addr, 4, 0));
    try std.testing.expectEqual(
        @as(?u32, npu_mod.field.status_reset),
        board.bus.tryRead(hx_periph.ethos_u55_base + npu_mod.off.status, 4),
    );
    const stream_at: u32 = 0x2400_1000;
    const words = npu_mod.cmd.encode(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    for (words, 0..) |w, idx| {
        try memory.writeWord(stream_at + @as(u32, @intCast(idx * 4)), w);
    }
    try std.testing.expect(board.bus.tryWrite(hx_periph.ethos_u55_base + npu_mod.off.qbase, 4, stream_at));
    try std.testing.expect(board.bus.tryWrite(hx_periph.ethos_u55_base + npu_mod.off.qsize, 4, npu_mod.cmd.header.bytes));
    try std.testing.expect(board.bus.tryWrite(hx_periph.ethos_u55_base + npu_mod.off.basep0, 4, 0x2400_2000));
    try std.testing.expect(board.bus.tryWrite(hx_periph.ethos_u55_base + npu_mod.off.basep0 + 8, 4, 0x2400_3000));
    try std.testing.expect(board.bus.tryWrite(hx_periph.ethos_u55_base + npu_mod.off.command, 4, npu_mod.field.cmd_run));
    try std.testing.expectEqual(@as(u32, 0), board.npu.jobs);

    // Release U55 (u55_state = 1): kick executes cleanly.
    try std.testing.expect(board.bus.tryWrite(u55_state_addr, 4, 1));
    try std.testing.expect(board.bus.tryWrite(hx_periph.ethos_u55_base + npu_mod.off.command, 4, npu_mod.field.cmd_run));
    try std.testing.expectEqual(@as(u32, 1), board.npu.jobs);
}

test "Grove Vision AI V2 wires OV5640 on DW-I2C0, SensorDP frame capture, GPIO, DW-SPI, WDT, RTC, uDMA, and plug.all" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var store = try Store.initFor(null, catalog.hx6538.memory);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };

    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &catalog.hx6538;
    const asks = [_]request.Request{
        try request.parse("max17048@i2c:touch@0x36"),
        try request.parse("eink@spi:spi0@ssl0"),
    };
    board.asks.keep(arena.allocator(), &asks);
    try board_wiring.attachBlocks(board, memory);

    // 1. Default OV5640 camera sensor answers chip ID 0x56 on DW-I2C0 (0x5400_1000, addr 0x3C).
    const i2c0 = hx_periph.dw_i2c.bases[0];
    const i2c_r = hx_periph.dw_i2c.regs;
    const i2c_b = hx_periph.dw_i2c.bits;
    try std.testing.expect(board.bus.tryWrite(i2c0 + i2c_r.ic_tar, 4, 0x3C));
    try std.testing.expect(board.bus.tryWrite(i2c0 + i2c_r.ic_enable, 4, 1));
    try std.testing.expect(board.bus.tryWrite(i2c0 + i2c_r.ic_data_cmd, 4, 0x30));
    try std.testing.expect(board.bus.tryWrite(i2c0 + i2c_r.ic_data_cmd, 4, 0x0A));
    try std.testing.expect(board.bus.tryWrite(i2c0 + i2c_r.ic_data_cmd, 4, i2c_b.data_cmd_read | i2c_b.data_cmd_stop));
    try std.testing.expectEqual(@as(?u32, 0x56), board.bus.tryRead(i2c0 + i2c_r.ic_data_cmd, 4));

    // 2. plug.all attached MAX17048 on DW-I2C1 (touch line) and e-ink on DW-SPI0.
    try std.testing.expect(board.hx.periph.i2c.channels[1].devices.find(0x36) != null);
    try std.testing.expect(board.hx.periph.spi.channels[0].device != null);

    // 3. SensorDP captures a gradient frame into SRAM0 and asserts WDMA1 IRQ 152.
    const dp_base = hx_periph.sensor_dp.dp_base;
    const ctrl_base = hx_periph.sensor_dp.ctrl_base;
    const dp_r = hx_periph.sensor_dp.dp_regs;
    const frame_dst: u32 = 0x2400_4000;
    try std.testing.expect(board.bus.tryWrite(dp_base + dp_r.inp_size, 4, (2 << 16) | 8));
    try std.testing.expect(board.bus.tryWrite(dp_base + dp_r.wdma1_base, 4, frame_dst));
    try std.testing.expect(board.bus.tryWrite(dp_base + dp_r.wdma1_enable, 4, 1));
    try std.testing.expect(board.bus.tryWrite(ctrl_base + hx_periph.sensor_dp.ctrl_regs.ctrl, 4, hx_periph.sensor_dp.bits.ctrl_trigger));
    try std.testing.expectEqual(@as(?u32, 1), board.bus.tryRead(dp_base + dp_r.frame_count, 4));

    // 4. uDMA copies 8 bytes from frame_dst to 0x2400_4100.
    const d0 = hx_periph.udma.bases[0];
    const ur = hx_periph.udma.regs;
    const uc = hx_periph.udma.ch_off;
    const ub = hx_periph.udma.bits;
    try std.testing.expect(board.bus.tryWrite(d0 + ur.config, 4, 1));
    try std.testing.expect(board.bus.tryWrite(d0 + ur.ch_base + uc.src_addr, 4, frame_dst));
    try std.testing.expect(board.bus.tryWrite(d0 + ur.ch_base + uc.dst_addr, 4, 0x2400_4100));
    try std.testing.expect(board.bus.tryWrite(d0 + ur.ch_base + uc.control, 4, 8 | ub.ctrl_si | ub.ctrl_di | ub.ctrl_i));
    try std.testing.expect(board.bus.tryWrite(d0 + ur.ch_base + uc.config, 4, ub.cfg_enable | ub.cfg_itc));
    var src_buf: [8]u8 = undefined;
    var dst_buf: [8]u8 = undefined;
    try memory.read(frame_dst, &src_buf);
    try memory.read(0x2400_4100, &dst_buf);
    try std.testing.expectEqualSlices(u8, &src_buf, &dst_buf);

    // 5. GPIO0, DW-SPI1 loopback, WDT0, and RTC0 respond on MMIO and raise their IRQs on tick.
    const g0 = hx_periph.gpio.bases[0];
    try std.testing.expect(board.bus.tryWrite(g0 + hx_periph.gpio.regs.swporta_ddr, 4, 0x1));
    try std.testing.expect(board.bus.tryWrite(g0 + hx_periph.gpio.regs.swporta_dr, 4, 0x1));
    try std.testing.expectEqual(@as(?u32, 0x1), board.bus.tryRead(g0 + hx_periph.gpio.regs.ext_porta, 4));

    const s1 = hx_periph.dw_spi.bases[1];
    try std.testing.expect(board.bus.tryWrite(s1 + hx_periph.dw_spi.regs.ctrlr0, 4, hx_periph.dw_spi.bits.ctrlr0_srl));
    try std.testing.expect(board.bus.tryWrite(s1 + hx_periph.dw_spi.regs.ssienr, 4, 1));
    try std.testing.expect(board.bus.tryWrite(s1 + hx_periph.dw_spi.regs.dr_base, 4, 0x7E));
    try std.testing.expectEqual(@as(?u32, 0x7E), board.bus.tryRead(s1 + hx_periph.dw_spi.regs.dr_base, 4));

    const r0 = hx_periph.rtc.bases[0];
    try std.testing.expect(board.bus.tryWrite(r0 + hx_periph.rtc.regs.lr, 4, 10));
    try std.testing.expect(board.bus.tryWrite(r0 + hx_periph.rtc.regs.mr, 4, 11));
    try std.testing.expect(board.bus.tryWrite(r0 + hx_periph.rtc.regs.imsc, 4, 1));
    try std.testing.expect(board.bus.tryWrite(r0 + hx_periph.rtc.regs.cr, 4, 1));

    const w0 = hx_periph.wdt.bases[0];
    try std.testing.expect(board.bus.tryWrite(w0 + hx_periph.wdt.regs.load, 4, 5));
    try std.testing.expect(board.bus.tryWrite(w0 + hx_periph.wdt.regs.control, 4, hx_periph.wdt.bits.ctrl_inten));

    const before = board.time.base.now();
    board.time.base.advance(400_000_000); // 1 second at 400 MHz
    try tick(&board.hx, &board.npu, &board.time.base, &board.console_input, memory, null, 224, 0, before);
    try std.testing.expect(board.hx.direct_irqs[0].irqSource().asserted(hx_periph.rtc.irqs[0]));
    try std.testing.expect(board.hx.direct_irqs[0].irqSource().asserted(hx_periph.wdt.irqs[0]));
    try std.testing.expect(board.hx.direct_irqs[0].irqSource().asserted(hx_periph.sensor_dp.irqs.wdma1));
    try std.testing.expect(board.hx.direct_irqs[0].irqSource().asserted(hx_periph.udma.irqs[0].tc));
}
