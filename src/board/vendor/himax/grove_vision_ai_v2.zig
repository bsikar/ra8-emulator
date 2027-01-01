//! Himax HX6538 (Seeed Grove Vision AI V2) board attachment, timer/UART/mailbox ticking, and direct IRQ routing.
const std = @import("std");

const Board = @import("../../board.zig").Board;
const board_snap = @import("../../snapshot/board.zig");
const board_wiring = @import("../../wiring.zig");
const catalog = @import("ra8_chip").core.machine.catalog;
const file = @import("ra8_snapshot").file;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const hx_periph = @import("ra8_chip").vendor.himax.hx6538;
const irq_source = @import("ra8_chip").periph.irq_source;
const Machine = @import("ra8_chip").core.machine.Machine;
const npu_mod = @import("ra8_chip").periph.npu;
const registry = @import("ra8_chip").periph.registry;
const sci_input = @import("ra8_chip").periph.sci.input;
const sci_line = @import("ra8_chip").periph.sci.line;
const second_core = @import("ra8_chip").core.second.core;
const second_wiring = @import("ra8_chip").core.second.wiring;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const timebase = @import("ra8_chip").periph.timebase;

pub const timer_hz: u64 = 24_000_000;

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
    for (hx_periph.timer.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    for (hx_periph.uart.irqs) |line| {
        lines.setLevelTriggered(line, true);
    }
    lines.setLevelTriggered(hx_periph.irqs.ethos_u55, true);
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
    npu.* = npu_mod.Npu.initAt(hx_periph.ethos_u55_base, npu_mod.config_u55_64);
    npu.memory = memory.asInitiator(.ethos_u55);
    try bus.add(npu.block());
}

pub fn tick(
    self: *State,
    npu: *const npu_mod.Npu,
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
    self.periph.timers.tick(@intCast(scaled / timebase.ns_per_s));
    console_input.pollPush(&self.periph.uarts.channels[0]);
    try syncLine(&self.direct_irqs[0], core0, irq0_lines, hx_periph.irqs.mailbox, self.periph.mailbox.pendingM());
    if (core1) |second| {
        try syncLine(
            &self.direct_irqs[1],
            second,
            irq1_lines,
            hx_periph.irqs.mailbox,
            self.periph.mailbox.pendingS(),
        );
    }
    try syncSharedIrqs(self, npu, core0, core1, irq0_lines, irq1_lines);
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
    try syncLine(&self.direct_irqs[0], core0, irq0_lines, hx_periph.irqs.ethos_u55, npu_irq);
    if (core1) |second| {
        try syncLine(&self.direct_irqs[1], second, irq1_lines, hx_periph.irqs.ethos_u55, npu_irq);
    }
    for (&self.periph.timers.channels, 0..) |*ch, idx| {
        const asserted = ch.irqAsserted();
        const line = hx_periph.timer.irqs[idx];
        try syncLine(&self.direct_irqs[0], core0, irq0_lines, line, asserted);
        if (core1) |second| try syncLine(&self.direct_irqs[1], second, irq1_lines, line, asserted);
    }
    for (&self.periph.uarts.channels, 0..) |*ch, idx| {
        const asserted = ch.irqAsserted();
        const line = hx_periph.uart.irqs[idx];
        try syncLine(&self.direct_irqs[0], core0, irq0_lines, line, asserted);
        if (core1) |second| try syncLine(&self.direct_irqs[1], second, irq1_lines, line, asserted);
    }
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

test "HX6538 snapshots persist board.hx round-trip and refuse WrongPart across ra8d2 and cortex-m55" {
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
        board.hx.periph.scu.cm55s_initsvtor = 0x3404_0000;
        board.hx.periph.scu.cm55s_state = 1;
        board.hx.periph.scu.cm55s_cpuwait = 0;
        board.hx.periph.mailbox.share[0] = 0x6538_CAFE;
        board.hx.periph.mailbox.cm55m_status = 0x03;
        board.hx.periph.uarts.channels[0].scr = 0x5A;
        board.hx.periph.uarts.channels[0].pushRx('V');
        board.hx.periph.timers.channels[0].reload = 8000;
        board.hx.periph.timers.channels[0].value = 1234;
        board.hx.direct_irqs[0].latched[0] = 1 << hx_periph.irqs.mailbox;
        board.hx.timer_rem = 42_000;
        try testSaveBoardSnapshot(board, &hx_bytes);
        const part_sec = (try file.Reader.find(hx_bytes.written(), .part)).?;
        try std.testing.expectEqualSlices(u8, &([_]u8{board_snap.named_part_tag} ++ "hx6538".*), part_sec.payload);
        try std.testing.expect((try file.Reader.find(hx_bytes.written(), .hx6538)) != null);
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
        try std.testing.expectEqual(@as(u32, 0x3404_0000), board.hx.periph.scu.cm55s_initsvtor);
        try std.testing.expect(board.hx.periph.scu.cm55sRunning());
        try std.testing.expectEqual(@as(u32, 0x6538_CAFE), board.hx.periph.mailbox.share[0]);
        try std.testing.expectEqual(@as(u32, 0x03), board.hx.periph.mailbox.cm55m_status);
        try std.testing.expectEqual(@as(u32, 0x5A), board.hx.periph.uarts.channels[0].scr);
        try std.testing.expectEqual(@as(usize, 1), board.hx.periph.uarts.channels[0].rx_len);
        try std.testing.expectEqual(@as(u32, 1234), board.hx.periph.timers.channels[0].value);
        try std.testing.expect(board.hx.direct_irqs[0].irqSource().asserted(hx_periph.irqs.mailbox));
        try std.testing.expectEqual(@as(u64, 42_000), board.hx.timer_rem);
        try std.testing.expectEqual(&board.serial.line, board.hx.periph.uarts.channels[0].console.?);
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
        board.hx.timer_rem = 777;
        try std.testing.expectError(error.WrongPart, board_snap.load(board, d2_bytes.written()));
        try std.testing.expectEqual(@as(u64, 777), board.hx.timer_rem);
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
