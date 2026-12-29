//! Multi-board CLI cluster session runner (RA8EMU-1456, 1460, 1599).
//!
//! Boots 2+ `ra8_session.harness.Harness` boards onto a single synchronized
//! `ra8_session.lab.cluster.Cluster` timeline, wires guest board peripherals
//! (`rswitch`, `can`, `c6`, `serial`, `pins`/`spi`/`riic`, `audio`/`analog`)
//! to requested virtual fabrics and recorders, streams PCAP-NG captures, and
//! writes VCD, Sigrok `.sr`, and WAV artifacts on completion.
const std = @import("std");

const audio_out = @import("../audio_out.zig");
const bridge = @import("bridge.zig");
const config = @import("config.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const wireshark = @import("wireshark.zig");

const lab = ra8_session.lab;

pub const Summary = struct {
    nodes_booted: usize = 0,
    quanta_executed: u64 = 0,
    final_ns: u64 = 0,
    pcap_packets: u64 = 0,
    logic_events: u64 = 0,
    audio_samples: usize = 0,
    eth_delivered: u64 = 0,
    uart_delivered: u64 = 0,
    can_delivered: u64 = 0,
    ble_delivered: u64 = 0,
};

/// Forwards fabric tap frames into the `--pcap` sink under one PCAP-NG interface.
const PcapTap = struct {
    sink: *wireshark.Sink,
    iface: u32,

    fn onPacket(ctx: *anyopaque, now_ns: u64, frame: []const u8) anyerror!void {
        const self: *PcapTap = @ptrCast(@alignCast(ctx));
        try self.sink.writePacket(self.iface, now_ns, frame);
    }
};

fn nodeIndex(cfg: *const config.Config, name: []const u8) ?usize {
    for (cfg.nodeSlice(), 0..) |spec, idx| {
        if (std.mem.eql(u8, spec.name, name)) return idx;
    }
    return null;
}

/// Reject `--link uart:A:B` endpoints that name no `--node`, before any board boots.
fn validateLinks(cfg: *const config.Config) !void {
    for (cfg.linkSlice()) |link| {
        if (link.kind != .uart_cross) continue;
        if (nodeIndex(cfg, link.node_a) == null or nodeIndex(cfg, link.node_b) == null) {
            return error.UnknownLinkNode;
        }
        if (std.mem.eql(u8, link.node_a, link.node_b)) return error.InvalidLinkSpec;
    }
}

fn wantsLink(cfg: *const config.Config, kind: config.LinkKind) bool {
    for (cfg.linkSlice()) |link| {
        if (link.kind == kind) return true;
    }
    return false;
}

/// The fabrics, recorders, and capture sink one run wires onto its cluster. It
/// holds pointers into itself, so it is opened in place and never moved.
const Rig = struct {
    eth: lab.eth_switch.EthSwitch,
    can: lab.canfd_bus.CanFdBus,
    ble: lab.ble_air.BleAirMedium,
    uarts: [config.max_links]lab.uart_cross.UartCrossover = undefined,
    uart_count: usize = 0,
    logic_rec: lab.logic.LogicRecorder = .{},
    audio_ring: lab.audio_ring.AudioRing,
    pcap_sink: ?wireshark.Sink = null,
    taps: [3]PcapTap = undefined,
    cluster: lab.cluster.Cluster,

    fn open(self: *Rig, io: std.Io, cfg: *const config.Config) !void {
        self.* = .{
            .eth = lab.eth_switch.EthSwitch.init(cfg.impairment_profile),
            .can = lab.canfd_bus.CanFdBus.init(cfg.impairment_profile),
            .ble = lab.ble_air.BleAirMedium.init(cfg.impairment_profile),
            .audio_ring = lab.audio_ring.AudioRing.init(cfg.audio_rate_hz, 2),
            .cluster = lab.cluster.Cluster.init(cfg.quantum_us * std.time.ns_per_us),
        };
        self.cluster.logic_recorder = &self.logic_rec;
        if (cfg.pcap_target) |target| self.pcap_sink = try wireshark.Sink.open(io, target);
    }

    fn close(self: *Rig, allocator: std.mem.Allocator) void {
        if (self.pcap_sink) |*sink| sink.close();
        for (self.uarts[0..self.uart_count]) |*link| {
            link.deinit(allocator);
        }
        self.logic_rec.deinit(allocator);
        self.ble.deinit(allocator);
        self.can.deinit(allocator);
        self.eth.deinit(allocator);
    }

    /// Put each requested `--link` fabric on the timeline and attach guest boards to it.
    fn attachLinks(
        self: *Rig,
        allocator: std.mem.Allocator,
        cfg: *const config.Config,
        actors: []bridge.BoardActor,
    ) !void {
        if (wantsLink(cfg, .eth_switch)) try self.attachEthLink(actors);
        if (wantsLink(cfg, .canfd)) try self.attachCanLink(actors);
        if (wantsLink(cfg, .ble)) try self.attachBleLink(actors);
        for (cfg.linkSlice()) |spec| {
            if (spec.kind == .uart_cross) try self.attachUart(allocator, cfg, spec, actors);
        }
    }

    fn attachEthLink(self: *Rig, actors: []bridge.BoardActor) !void {
        self.cluster.eth = &self.eth;
        if (try self.tap(.ethernet, "eth-switch", 0)) {
            self.eth.tap = .{ .context = &self.taps[0], .onPacketFn = PcapTap.onPacket };
        }
        for (actors) |*actor| {
            try actor.attachEth(&self.eth);
        }
    }

    fn attachCanLink(self: *Rig, actors: []bridge.BoardActor) !void {
        self.cluster.canfd = &self.can;
        if (try self.tap(.can_socketcan, "canfd", 1)) {
            self.can.tap = .{ .context = &self.taps[1], .onSocketCanFn = PcapTap.onPacket };
        }
        for (actors) |*actor| {
            try actor.attachCan(&self.can);
        }
    }

    fn attachBleLink(self: *Rig, actors: []bridge.BoardActor) !void {
        self.cluster.ble = &self.ble;
        if (try self.tap(.bluetooth_le_ll, "ble", 2)) {
            self.ble.tap = .{ .context = &self.taps[2], .onBlePacketFn = PcapTap.onPacket };
        }
        for (actors) |*actor| {
            try actor.attachBle(&self.ble);
        }
    }

    /// Register `slot`'s PCAP-NG interface when a sink is open; false when there is none.
    fn tap(self: *Rig, link_type: lab.pcapng.LinkType, name: []const u8, slot: usize) !bool {
        const sink = &(self.pcap_sink orelse return false);
        self.taps[slot] = .{ .sink = sink, .iface = try sink.addInterface(link_type, name) };
        return true;
    }

    fn attachUart(
        self: *Rig,
        allocator: std.mem.Allocator,
        cfg: *const config.Config,
        spec: config.LinkSpec,
        actors: []bridge.BoardActor,
    ) !void {
        const idx_a = nodeIndex(cfg, spec.node_a) orelse return error.UnknownLinkNode;
        const idx_b = nodeIndex(cfg, spec.node_b) orelse return error.UnknownLinkNode;
        const link = &self.uarts[self.uart_count];
        link.* = lab.uart_cross.UartCrossover.init(spec.baud_rate, cfg.impairment_profile);
        self.uart_count += 1;

        var label: [48]u8 = undefined;
        const a_name = try std.fmt.bufPrint(&label, "{s}_tx", .{spec.node_a});
        const a_ch = try self.logic_rec.addChannel(a_name, .uart, 1, 1);
        const b_name = try std.fmt.bufPrint(&label, "{s}_tx", .{spec.node_b});
        const b_ch = try self.logic_rec.addChannel(b_name, .uart, 1, 1);
        link.logic_tap = .{ .recorder = &self.logic_rec, .allocator = allocator, .a_tx_ch = a_ch, .b_tx_ch = b_ch };

        try actors[idx_a].attachUart(link, .a, spec.channel_a);
        try actors[idx_b].attachUart(link, .b, spec.channel_b);
        try self.cluster.addUartLink(link);
    }

    fn writeArtifacts(self: *Rig, allocator: std.mem.Allocator, io: std.Io, cfg: *const config.Config) !usize {
        if (cfg.vcd_path) |path| try writeVcdFile(io, path, &self.logic_rec);
        if (cfg.sigrok_path) |path| try writeSigrokFile(allocator, io, path, &self.logic_rec, cfg.sigrok_rate_hz);
        const path = cfg.wav_path orelse return 0;
        return audio_out.writePcmRingWav(&self.audio_ring, path, io);
    }
};

/// Execute a multi-board cluster run according to `cfg` and write requested artifacts.
pub fn execute(allocator: std.mem.Allocator, io: std.Io, cfg: *const config.Config) !Summary {
    try validateLinks(cfg);
    const file_ops = ra8_host.session_files.cwd(ra8_session.file_ops.Ops);
    const actors = try allocator.alloc(bridge.BoardActor, cfg.node_count);
    defer allocator.free(actors);

    var booted: usize = 0;
    defer {
        for (actors[0..booted]) |*actor| {
            actor.deinit();
        }
    }
    for (cfg.nodeSlice(), 0..) |spec, idx| {
        try actors[idx].open(allocator, io, file_ops, @intCast(idx), spec);
        booted += 1;
    }

    var rig: Rig = undefined;
    try rig.open(io, cfg);
    defer rig.close(allocator);
    for (actors[0..booted], cfg.nodeSlice()) |*actor, spec| {
        _ = try rig.cluster.addNode(spec.name, actor.driver());
        _ = try rig.logic_rec.addChannel(spec.name, .gpio, 1, 0);
        actor.attachRecorders(&rig.logic_rec, &rig.audio_ring);
    }
    try rig.attachLinks(allocator, cfg, actors[0..booted]);

    const stats = try rig.cluster.runUntil(allocator, cfg.duration_ms * std.time.ns_per_ms);
    const wav_samples = try rig.writeArtifacts(allocator, io, cfg);
    return .{
        .nodes_booted = booted,
        .quanta_executed = stats.quanta_executed,
        .final_ns = stats.final_ns,
        .pcap_packets = if (rig.pcap_sink) |*sink| sink.stream.packets_written else 0,
        .logic_events = rig.logic_rec.total_recorded,
        .audio_samples = wav_samples,
        .eth_delivered = stats.eth_delivered,
        .uart_delivered = stats.uart_delivered,
        .can_delivered = stats.can_delivered,
        .ble_delivered = stats.ble_delivered,
    };
}

/// Write `rec` to a host `.vcd` file at `path`.
pub fn writeVcdFile(io: std.Io, path: []const u8, rec: *const lab.logic.LogicRecorder) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var fw = file.writer(io, &buf);
    try lab.vcd.write(&fw.interface, rec, .{});
    try fw.interface.flush();
}

/// Write `rec` to a host Sigrok `.sr` ZIP archive at `path`.
pub fn writeSigrokFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    rec: *const lab.logic.LogicRecorder,
    sample_rate_hz: u64,
) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var fw = file.writer(io, &buf);
    try lab.sigrok.write(&fw.interface, allocator, rec, .{ .sample_rate_hz = sample_rate_hz });
    try fw.interface.flush();
}

fn printSummary(out: *std.Io.Writer, summary: Summary) !void {
    try out.print(
        "cluster: {d} board(s), {d} quanta ({d} ns), eth={d} uart={d} can={d} ble={d}, " ++
            "{d} pcap pkt(s), {d} logic event(s), {d} wav sample(s)\n",
        .{
            summary.nodes_booted,
            summary.quanta_executed,
            summary.final_ns,
            summary.eth_delivered,
            summary.uart_delivered,
            summary.can_delivered,
            summary.ble_delivered,
            summary.pcap_packets,
            summary.logic_events,
            summary.audio_samples,
        },
    );
}

/// `ra8_emulator cluster ...`: `argv` is the full process argv (verb at index 1).
/// Usage and run errors go to stderr with exit code 2 (bad arguments) or 1 (run failure).
pub fn main(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !u8 {
    var stdout_buf: [512]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &stdout_buf);
    var stderr = std.Io.File.stderr().writerStreaming(io, &.{});
    const rest = if (argv.len > 2) argv[2..] else argv[0..0];
    const cfg = config.parse(rest) catch |err| {
        try stderr.interface.print("cluster: {s}\n{s}", .{ @errorName(err), usage });
        return 2;
    };
    const summary = execute(allocator, io, &cfg) catch |err| {
        try stderr.interface.print("cluster: run failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    try printSummary(&stdout.interface, summary);
    try stdout.interface.flush();
    return 0;
}

pub const usage =
    \\usage: ra8_emulator cluster --node NAME=ELF [--part PART] [--board FILE] [--cpu1 ELF] ...
    \\       [--link eth-switch|canfd|ble|uart:A[.CH]:B[.CH][:BAUD]]... [--impair SPEC]
    \\       [--pcap FILE|tcp://HOST:PORT|tcp-listen://HOST:PORT]
    \\       [--vcd FILE] [--sr FILE] [--wav FILE]
    \\       [--duration-ms N] [--quantum-us N] [--sr-rate HZ] [--audio-rate HZ]
    \\
;

test "writeVcdFile and writeSigrokFile round-trip captured waveforms on host filesystem" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var rec: lab.logic.LogicRecorder = .{};
    defer rec.deinit(alloc);
    const ch = try rec.addChannel("UART0_TX", .uart, 1, 1);
    try rec.recordUartByte(alloc, 100, 100, ch, 'R');

    const root_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root_path);
    const vcd_path = try std.fs.path.join(alloc, &.{ root_path, "test.vcd" });
    defer alloc.free(vcd_path);
    const sr_path = try std.fs.path.join(alloc, &.{ root_path, "test.sr" });
    defer alloc.free(sr_path);

    try writeVcdFile(io, vcd_path, &rec);
    try writeSigrokFile(alloc, io, sr_path, &rec, 1_000_000);

    const vcd_bytes = try std.Io.Dir.cwd().readFileAlloc(io, vcd_path, alloc, .limited(64 * 1024));
    defer alloc.free(vcd_bytes);
    try std.testing.expect(std.mem.indexOf(u8, vcd_bytes, "UART0_TX") != null);

    const sr_bytes = try std.Io.Dir.cwd().readFileAlloc(io, sr_path, alloc, .limited(64 * 1024));
    defer alloc.free(sr_bytes);
    try std.testing.expectEqual(@as(u32, 0x0403_4B50), std.mem.readInt(u32, sr_bytes[0..4], .little));

    const wav_path = try std.fs.path.join(alloc, &.{ root_path, "test.wav" });
    defer alloc.free(wav_path);
    var ring = lab.audio_ring.AudioRing.init(48_000, 2);
    ring.pushSamples(&.{ 1024, -1024, 2048, -2048 });
    const wav_samples = try audio_out.writePcmRingWav(&ring, wav_path, io);
    try std.testing.expectEqual(@as(usize, 4), wav_samples);
    const wav_bytes = try std.Io.Dir.cwd().readFileAlloc(io, wav_path, alloc, .limited(64 * 1024));
    defer alloc.free(wav_bytes);
    try std.testing.expectEqualStrings("RIFF", wav_bytes[0..4]);
    try std.testing.expectEqual(@as(usize, 44 + 8), wav_bytes.len);
}
