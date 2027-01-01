//! Per-session Virtual Lab (LogicRecorder + AudioRing) and CPU coverage
//! (`cpu_coverage.Recorder` + `McdcTracker`) wiring for `Served` (RA8EMU-1598).
const std = @import("std");

const board_event_sink = @import("ra8_board").event_sink;
const coverage_handlers = @import("session/coverage_handlers.zig");
const cpu_coverage = @import("ra8_chip").core.cpu.coverage;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const dac = @import("ra8_chip").periph.dac;
const ext_console = @import("session/ext_console.zig");
const gpio = @import("ra8_chip").periph.gpio;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const harness = @import("ra8_session").harness;
const lab_handlers = @import("session/lab_handlers.zig");
const proto = @import("session/rpc.zig");
const ra8_session = @import("ra8_session");
const registry = @import("ra8_chip").periph.registry;
const reset = @import("ra8_chip").periph.reset;
const sci = @import("ra8_chip").periph.sci;
const served_mod = @import("served_setup.zig");
const server = @import("session/server.zig");
const ssie = @import("ra8_chip").periph.ssie;

const lab = ra8_session.lab;
const uart_bit_ns: u64 = 8_680; // ~115200 bps nominal bit period for logic waveforms

const BranchInfo = struct {
    width: u8,
    is_cond_branch: bool,
};

fn isWideThumb(hw1: u16) bool {
    return (hw1 >> 11) >= 0b11101;
}

fn classifyThumb(hw1: u16, hw2: u16) BranchInfo {
    if (isWideThumb(hw1)) {
        const is_b_cond_t3 = (hw1 & 0xF800) == 0xF000 and
            (hw2 & 0xD000) == 0x8000 and
            ((hw1 >> 6) & 0xF) < 0xE;
        return .{ .width = 4, .is_cond_branch = is_b_cond_t3 };
    }
    const is_b_cond_t1 = (hw1 & 0xF000) == 0xD000 and (hw1 & 0x0F00) < 0x0E00;
    const is_cbz_cbnz = (hw1 & 0xF500) == 0xB100;
    return .{ .width = 2, .is_cond_branch = is_b_cond_t1 or is_cbz_cbnz };
}

const CoreCoverage = struct {
    recorder: cpu_coverage.Recorder = .{},
    mcdc: cpu_coverage.McdcTracker = .{},
    memory: ?Guest = null,
    prev_pc: ?u32 = null,
    prev_width: u8 = 0,
    prev_cond_branch: bool = false,
    next_listener: ?cpu_mod.RetireListener = null,
    target_cpu: ?*cpu_mod.Cpu = null,
    listening: bool = false,

    /// Bind target core lazily without hooking `retire_listener` until coverage is
    /// queried or reset, keeping JIT, BlockCache, and ParkSkip active by default.
    fn bind(self: *CoreCoverage, cpu: *cpu_mod.Cpu, memory: ?Guest) void {
        self.detach();
        self.target_cpu = cpu;
        self.memory = memory;
        self.prev_pc = null;
        self.prev_width = 0;
        self.prev_cond_branch = false;
    }

    fn activate(self: *CoreCoverage, seed_blocks: bool) void {
        if (self.listening) return;
        const cpu = self.target_cpu orelse return;
        self.recorder.enable();
        self.mcdc.enable();
        if (seed_blocks) self.seedFromBlockCache(cpu);
        self.next_listener = cpu.retire_listener;
        cpu.retire_listener = .{ .context = self, .instructionFn = onRetired };
        self.listening = true;
    }

    fn seedFromBlockCache(self: *CoreCoverage, cpu: *const cpu_mod.Cpu) void {
        if (cpu.retired == 0) return;
        if (cpu.blocks) |cache| self.seedSets(&cache.sets);
        if (self.recorder.blocks_used == 0) self.recorder.recordBlock(cpu.regs.pc);
    }

    fn seedSets(self: *CoreCoverage, sets: anytype) void {
        for (sets) |meta| {
            var mask = meta.occupied;
            while (mask != 0) {
                const w: usize = @ctz(mask);
                mask &= mask - 1;
                self.recorder.recordBlock(meta.starts[w]);
            }
        }
    }

    fn detach(self: *CoreCoverage) void {
        if (self.listening) {
            self.unhookListener();
            self.listening = false;
        }
        self.target_cpu = null;
        self.memory = null;
        self.next_listener = null;
    }

    fn unhookListener(self: *CoreCoverage) void {
        const cpu = self.target_cpu orelse return;
        const cur = cpu.retire_listener orelse return;
        if (cur.context == @as(*anyopaque, self) and cur.instructionFn == onRetired) {
            cpu.retire_listener = self.next_listener;
        }
    }

    fn resetState(self: *CoreCoverage) void {
        self.recorder.reset();
        self.mcdc.reset();
        self.prev_pc = null;
        self.prev_width = 0;
        self.prev_cond_branch = false;
    }

    fn onRetired(ctx: *anyopaque, pc: u32) void {
        const self: *CoreCoverage = @ptrCast(@alignCast(ctx));
        self.recorder.recordRetiredPc(pc, self.prev_pc, self.prev_width, self.prev_cond_branch);
        const info = self.decodeAt(pc);
        self.prev_pc = pc & ~@as(u32, 1);
        self.prev_width = info.width;
        self.prev_cond_branch = info.is_cond_branch;
        if (self.next_listener) |next| next.instruction(pc);
    }

    fn decodeAt(self: *const CoreCoverage, raw_pc: u32) BranchInfo {
        const mem = self.memory orelse return .{ .width = 2, .is_cond_branch = false };
        const pc = raw_pc & ~@as(u32, 1);
        var bytes: [4]u8 = .{ 0, 0, 0, 0 };
        mem.read(pc, bytes[0..2]) catch return .{ .width = 2, .is_cond_branch = false };
        const hw1 = std.mem.readInt(u16, bytes[0..2], .little);
        if (!isWideThumb(hw1)) return classifyThumb(hw1, 0);
        mem.read(pc +% 2, bytes[2..4]) catch return .{ .width = 4, .is_cond_branch = false };
        const hw2 = std.mem.readInt(u16, bytes[2..4], .little);
        return classifyThumb(hw1, hw2);
    }
};

pub const State = struct {
    gpa: std.mem.Allocator,
    owner: *harness.Harness,
    console_ring: ?*ext_console.ConsoleRing = null,
    logic: lab.logic.LogicRecorder = .{},
    audio: lab.audio_ring.AudioRing = lab.audio_ring.AudioRing.init(48_000, 2),
    ssie_taps: [ssie.channel_count]lab.audio_ring.SsieTapAdapter = undefined,
    ssie_attached: bool = false,
    last_dac_outputs: [dac.channel_count]u32 = .{ 0, 0 },
    gpio_ch: [gpio.port_count][16]?u16 = @splat(@splat(null)),
    uart_ch: [10]?u16 = @splat(null),
    prev_gpio_tap: ?gpio.Gpio.EventTap = null,
    prev_uart_tap: ?sci.Tap = null,
    prev_event_sink: ?board_event_sink.EventSink = null,
    cov: [2]CoreCoverage = .{ .{}, .{} },

    fn attachBoardTaps(self: *State) void {
        const board = self.owner.board();
        for (&board.audio.channels, 0..) |*ch, idx| {
            self.ssie_taps[idx] = .{
                .ring = &self.audio,
                .ssicr = &ch.ssicr,
                .next = ch.listener,
            };
            ch.listener = self.ssie_taps[idx].tap();
        }
        self.ssie_attached = true;
        for (&board.analog.channels, 0..) |*ch, idx| {
            self.last_dac_outputs[idx] = ch.outputs;
        }
        self.prev_gpio_tap = board.pins.event_tap;
        board.pins.event_tap = .{ .context = self, .changedFn = onGpio };
        self.prev_uart_tap = board.serial.tap;
        board.serial.tap = .{ .ctx = self, .sent = onUart };
        self.prev_event_sink = board.event_sink;
        board.event_sink = .{
            .context = self,
            .observeFn = onObserve,
            .resetFn = onReset,
        };
    }

    fn detachBoardTaps(self: *State) void {
        const board = self.owner.board();
        if (self.ssie_attached) {
            for (&board.audio.channels, 0..) |*ch, idx| {
                ch.listener = self.ssie_taps[idx].next;
            }
            self.ssie_attached = false;
        }
        board.pins.event_tap = self.prev_gpio_tap;
        board.serial.tap = self.prev_uart_tap;
        board.event_sink = self.prev_event_sink;
    }

    fn syncDac(self: *State) void {
        const board = self.owner.board();
        for (&board.analog.channels, 0..) |*ch, idx| {
            if (ch.outputs != self.last_dac_outputs[idx]) {
                self.last_dac_outputs[idx] = ch.outputs;
                self.audio.pushDacCode(ch.code());
            }
        }
    }

    fn ensureGpioChannel(self: *State, port: u8, pin: u4) ?u16 {
        if (self.gpio_ch[port][pin]) |id| return id;
        var name_buf: [16]u8 = undefined;
        const label = std.fmt.bufPrint(&name_buf, "P{X}{d:0>2}", .{ port, pin }) catch return null;
        const id = self.logic.addChannel(label, .gpio, 1, 0) catch return null;
        self.gpio_ch[port][pin] = id;
        return id;
    }

    fn ensureUartChannel(self: *State, channel: usize) ?u16 {
        if (self.uart_ch[channel]) |id| return id;
        var name_buf: [16]u8 = undefined;
        const label = std.fmt.bufPrint(&name_buf, "SCI{d}_TX", .{channel}) catch return null;
        const id = self.logic.addChannel(label, .uart, 1, 1) catch return null;
        self.uart_ch[channel] = id;
        return id;
    }

    fn onGpio(ctx: *anyopaque, port: u8, levels: u16, changed: u16, origin: gpio.Gpio.EventOrigin) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        if (self.prev_gpio_tap) |prev| prev.changedFn(prev.context, port, levels, changed, origin);
        if (port >= gpio.port_count or changed == 0) return;
        const ts = self.owner.board().time.base.now();
        var mask = changed;
        while (mask != 0) {
            const pin: u4 = @intCast(@ctz(mask));
            mask &= mask - 1;
            const ch = self.ensureGpioChannel(port, pin) orelse continue;
            self.logic.recordPin(self.gpa, ts, ch, ((levels >> pin) & 1) != 0) catch |err| {
                std.log.debug("served_lab pin drop: {s}", .{@errorName(err)});
            };
        }
    }

    fn onUart(ctx: *anyopaque, channel: usize, byte: u8) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        if (self.prev_uart_tap) |prev| prev.sent(prev.ctx, channel, byte);
        if (self.console_ring) |ring| ring.push(@truncate(channel), byte);
        if (channel >= self.uart_ch.len) return;
        const ch = self.ensureUartChannel(channel) orelse return;
        const ts = self.owner.board().time.base.now();
        self.logic.recordUartByte(self.gpa, ts, uart_bit_ns, ch, byte) catch |err| {
            std.log.debug("served_lab uart drop: {s}", .{@errorName(err)});
        };
    }

    fn onObserve(ctx: *anyopaque, issuer: registry.Issuer, now_ns: u64, obs: board_event_sink.Observation) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.syncDac();
        if (self.prev_event_sink) |prev| prev.observeFn(prev.context, issuer, now_ns, obs);
    }

    fn onReset(ctx: *anyopaque, issuer: registry.Issuer, source: reset.Source, now_ns: u64) void {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.syncDac();
        if (self.prev_event_sink) |prev| prev.resetFn(prev.context, issuer, source, now_ns);
    }

    fn getLogic(ctx: *anyopaque) ?*const lab.logic.LogicRecorder {
        const self: *State = @ptrCast(@alignCast(ctx));
        return &self.logic;
    }

    fn getAudio(ctx: *anyopaque) ?*const lab.audio_ring.AudioRing {
        const self: *State = @ptrCast(@alignCast(ctx));
        self.syncDac();
        return &self.audio;
    }

    fn getRecorder(ctx: *anyopaque, core_idx: usize) ?*const cpu_coverage.Recorder {
        if (core_idx >= 2) return null;
        const self: *State = @ptrCast(@alignCast(ctx));
        if (self.cov[core_idx].target_cpu == null) return null;
        self.cov[core_idx].activate(true);
        return &self.cov[core_idx].recorder;
    }

    fn getMcdc(ctx: *anyopaque, core_idx: usize) ?*const cpu_coverage.McdcTracker {
        if (core_idx >= 2) return null;
        const self: *State = @ptrCast(@alignCast(ctx));
        if (self.cov[core_idx].target_cpu == null) return null;
        self.cov[core_idx].activate(true);
        return &self.cov[core_idx].mcdc;
    }

    fn doReset(ctx: *anyopaque, core_idx: usize) void {
        if (core_idx >= 2) return;
        const self: *State = @ptrCast(@alignCast(ctx));
        if (self.cov[core_idx].target_cpu == null) return;
        self.cov[core_idx].activate(false);
        self.cov[core_idx].resetState();
    }
};

pub fn attach(self: *served_mod.Served, allocator: std.mem.Allocator) !void {
    const state = try allocator.create(State);
    state.* = .{ .gpa = allocator, .owner = &self.owner, .console_ring = self.context.ext.console_ring };
    if (state.console_ring != null) {
        self.context.ext.direct_uart_tap = true;
        if (self.context.ext.console_feed) |id| {
            self.owner.session().unsubscribe(id);
            self.context.ext.console_feed = null;
        }
    }
    self.lab_state = state;
    state.attachBoardTaps();
    const mem0 = self.owner.board().cpu0;
    state.cov[0].bind(self.owner.primaryCpu(), mem0);
    if (self.second) |cpu1| state.cov[1].bind(cpu1.cpu(), cpu1.guest());
    self.context.lab = .{
        .context = state,
        .logicFn = State.getLogic,
        .audioFn = State.getAudio,
    };
    self.context.coverage = .{
        .context = state,
        .recorderFn = State.getRecorder,
        .mcdcFn = State.getMcdc,
        .resetFn = State.doReset,
    };
}

pub fn attachSecond(self: *served_mod.Served) void {
    const state = self.lab_state orelse return;
    const cpu1 = self.second orelse return;
    state.cov[1].bind(cpu1.cpu(), cpu1.guest());
}

pub fn detachSecond(self: *served_mod.Served) void {
    const state = self.lab_state orelse return;
    state.cov[1].detach();
}

pub fn detach(self: *served_mod.Served) void {
    const state = self.lab_state orelse return;
    self.context.lab = null;
    self.context.coverage = null;
    state.cov[1].detach();
    state.cov[0].detach();
    state.detachBoardTaps();
    state.logic.deinit(state.gpa);
    state.gpa.destroy(state);
    self.lab_state = null;
}

const rpc = server.rpc_lib;

fn callOverLoopback(
    comptime Reply: type,
    comptime Args: type,
    client: *proto.Client,
    host: *server.Host,
    tx: []u8,
    method: proto.Method,
    args: Args,
) !Reply {
    _ = try client.call(Args, @backingInt(method), args, 0, tx);
    _ = try host.poll(tx);
    while (try client.poll(tx)) |inc| {
        switch (inc) {
            .response => |resp| switch (resp.result) {
                .ok => |bytes| return try proto.decode(Reply, bytes),
                .err => return error.RpcRefused,
            },
            .event, .ready => {},
        }
    }
    return error.NoResponse;
}

test "live Served RPC 0x01AB..0x01AE returns real guest coverage, logic transitions, and SSIE/DAC audio" {
    const gpa = std.testing.allocator;
    var opened: served_mod.Served = undefined;
    try opened.open(gpa, std.testing.io, "tests/fixtures/gpio/blink.elf", null, null);
    defer opened.deinit();

    try std.testing.expect(opened.context.lab != null);
    try std.testing.expect(opened.context.coverage != null);

    const Env = proto.Client.Env;
    const p0 = try gpa.alloc(u8, 2 * Env.max_frame);
    defer gpa.free(p0);
    const p1 = try gpa.alloc(u8, 2 * Env.max_frame);
    defer gpa.free(p1);
    const client_rx = try gpa.alloc(u8, 2 * Env.max_frame);
    defer gpa.free(client_rx);
    var loop = rpc.Loopback.init(p0, p1);
    var client = try proto.Client.init(loop.a(), client_rx, proto.capabilities);
    var host = server.Host.init(loop.b(), opened.rx, &opened.context);
    try client.greet(opened.tx);
    _ = try host.poll(opened.tx);
    _ = try client.poll(opened.tx);

    // 1. Run guest firmware to record real CPU basic-block & branch coverage.
    _ = try callOverLoopback(
        proto.Ack,
        proto.Run,
        &client,
        &host,
        opened.tx,
        .run,
        .{ .core = .cpu0, .mode = .run, .budget = 2_000 },
    );
    const cov_snap = try callOverLoopback(
        coverage_handlers.SnapshotReply,
        proto.CoreOnly,
        &client,
        &host,
        opened.tx,
        .coverage_snapshot,
        .{ .core = .cpu0 },
    );
    const cov_parsed = try std.json.parseFromSlice(std.json.Value, gpa, cov_snap.json, .{});
    defer cov_parsed.deinit();
    const summary = cov_parsed.value.object.get("summary").?.object;
    const total_blocks = summary.get("lines_hit").?.integer + summary.get("unmapped_blocks").?.integer;
    try std.testing.expect(total_blocks > 0);

    // 2. Reset coverage (0x01AC) and verify counts drop back to 0.
    const rst = try callOverLoopback(
        proto.Ack,
        proto.CoreOnly,
        &client,
        &host,
        opened.tx,
        .coverage_reset,
        .{ .core = .cpu0 },
    );
    try std.testing.expectEqual(@as(u8, 1), rst.accepted);
    const cov_after = try callOverLoopback(
        coverage_handlers.SnapshotReply,
        proto.CoreOnly,
        &client,
        &host,
        opened.tx,
        .coverage_snapshot,
        .{ .core = .cpu0 },
    );
    const after_parsed = try std.json.parseFromSlice(std.json.Value, gpa, cov_after.json, .{});
    defer after_parsed.deinit();
    const after_sum = after_parsed.value.object.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 0), after_sum.get("lines_hit").?.integer);
    try std.testing.expectEqual(@as(i64, 0), after_sum.get("unmapped_blocks").?.integer);

    // 3. Drive GPIO and UART on the live board and verify 0x01AD (JSON & VCD).
    const board = opened.owner.board();
    board.pins.applyWrite(gpio.regAddress(6, gpio.pcntr1), 4, (@as(u32, 1) << 16) | 1);
    board.serial.write(sci.regAddress(sci.console_channel, sci.off_ccr0), 4, sci.ccr0.te);
    board.serial.write(sci.regAddress(sci.console_channel, sci.off_tdr), 4, 'A');

    const logic_json = try callOverLoopback(
        lab_handlers.LogicSnapshotReply,
        lab_handlers.LogicSnapshotArgs,
        &client,
        &host,
        opened.tx,
        .lab_logic_snapshot,
        .{ .since_ns = 0, .until_ns = 0, .max_events = 256, .format = .json },
    );
    try std.testing.expect(logic_json.returned_events > 0);
    const logic_vcd = try callOverLoopback(
        lab_handlers.LogicSnapshotReply,
        lab_handlers.LogicSnapshotArgs,
        &client,
        &host,
        opened.tx,
        .lab_logic_snapshot,
        .{ .since_ns = 0, .until_ns = 0, .max_events = 256, .format = .vcd },
    );
    try std.testing.expect(std.mem.indexOf(u8, logic_vcd.data, "P600") != null);
    try std.testing.expect(std.mem.indexOf(u8, logic_vcd.data, "SCI") != null);

    // 4. Drive SSIE0 and DAC_B0 and verify 0x01AE returns real PCM samples.
    const ssie0 = ssie.channelAddress(0);
    board.audio.write(ssie0 + ssie.off_ssicr, 4, ssie.field.ten | (1 << ssie.tap.dwl_shift) | ssie.tap.pdta);
    board.audio.write(ssie0 + ssie.off_ssiftdr, 4, 0x0000_1234);
    board.analog.write(dac.win_base + dac.off_dacr0, 4, dac.field.dacen);
    board.analog.write(dac.win_base + dac.off_dadr, 2, 4095);

    const audio = try callOverLoopback(
        lab_handlers.AudioPollReply,
        lab_handlers.AudioPollArgs,
        &client,
        &host,
        opened.tx,
        .lab_audio_poll,
        .{ .since_seq = 0, .max_samples = 16 },
    );
    try std.testing.expectEqual(@as(u64, 2), audio.next_seq);
    try std.testing.expectEqual(@as(usize, 4), audio.pcm_le16.len);
    try std.testing.expectEqual(@as(i16, 0x1234), std.mem.readInt(i16, audio.pcm_le16[0..2], .little));
    try std.testing.expect(std.mem.readInt(i16, audio.pcm_le16[2..4], .little) > 30_000);
}
