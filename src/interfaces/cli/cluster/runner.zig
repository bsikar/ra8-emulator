//! Multi-board CLI cluster session runner (RA8EMU-1456, 1460).
//!
//! Boots 2+ `ra8_session.harness.Harness` boards onto a single synchronized
//! `ra8_session.lab.cluster.Cluster` timeline, wires requested virtual fabrics
//! and impairment profiles, streams PCAP-NG captures, and writes VCD, Sigrok
//! `.sr`, and WAV artifacts on completion.
const std = @import("std");

const audio_out = @import("../audio_out.zig");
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
};

const BoardActor = struct {
    harness: ra8_session.harness.Harness,
    instructions_per_quantum: u64 = 1000,

    fn driver(self: *BoardActor) lab.cluster.NodeDriver {
        return .{ .context = self, .stepFn = step };
    }

    fn step(ctx: *anyopaque, _: u16, _: u64, _: u64) !void {
        const self: *BoardActor = @ptrCast(@alignCast(ctx));
        _ = self.harness.session().run(.cpu0, .{ .mode = .run, .budget = self.instructions_per_quantum }) catch |err| {
            if (err == error.CoreNotAttached) return;
            return err;
        };
    }
};

/// Execute a multi-board cluster run according to `cfg` and write requested artifacts.
pub fn execute(allocator: std.mem.Allocator, io: std.Io, cfg: *const config.Config) !Summary {
    const file_ops = ra8_host.session_files.ops(ra8_session.file_ops.Ops);
    var actors: [config.max_nodes]BoardActor = undefined;
    var booted: usize = 0;
    errdefer {
        for (actors[0..booted]) |*actor| {
            actor.harness.deinit();
        }
    }

    for (cfg.nodeSlice()) |spec| {
        actors[booted] = .{
            .harness = try ra8_session.harness.open(allocator, io, .{
                .elf_path = spec.elf_path,
                .files = file_ops,
            }),
        };
        booted += 1;
    }
    defer {
        for (actors[0..booted]) |*actor| {
            actor.harness.deinit();
        }
    }

    var eth = lab.eth_switch.EthSwitch.init(cfg.impairment_profile);
    defer eth.deinit(allocator);
    var can = lab.canfd_bus.CanFdBus.init(cfg.impairment_profile);
    defer can.deinit(allocator);
    var ble = lab.ble_air.BleAirMedium.init(cfg.impairment_profile);
    defer ble.deinit(allocator);
    var logic_rec: lab.logic.LogicRecorder = .{};
    defer logic_rec.deinit(allocator);
    var audio_ring = lab.audio_ring.AudioRing.init(cfg.audio_rate_hz, 2);

    var pcap_sink: ?wireshark.Sink = if (cfg.pcap_target) |target| try wireshark.Sink.open(io, target) else null;
    defer if (pcap_sink) |*sink| sink.close();

    var cluster = lab.cluster.Cluster.init(cfg.quantum_us * std.time.ns_per_us);
    cluster.eth = &eth;
    cluster.canfd = &can;
    cluster.ble = &ble;
    cluster.logic_recorder = &logic_rec;

    for (actors[0..booted], 0..) |*actor, idx| {
        const name = cfg.nodes[idx].name;
        _ = try cluster.addNode(name, actor.driver());
        _ = try logic_rec.addChannel(name, .gpio, 1, 0);
    }

    const target_ns = cfg.duration_ms * std.time.ns_per_ms;
    const stats = try cluster.runUntil(allocator, target_ns);

    if (cfg.vcd_path) |path| {
        try writeVcdFile(io, path, &logic_rec);
    }
    if (cfg.sigrok_path) |path| {
        try writeSigrokFile(allocator, io, path, &logic_rec, cfg.sigrok_rate_hz);
    }
    var wav_samples: usize = 0;
    if (cfg.wav_path) |path| {
        wav_samples = try audio_out.writePcmRingWav(&audio_ring, path, io);
    }

    return .{
        .nodes_booted = booted,
        .quanta_executed = stats.quanta_executed,
        .final_ns = stats.final_ns,
        .pcap_packets = if (pcap_sink) |*sink| sink.stream.packets_written else 0,
        .logic_events = logic_rec.total_recorded,
        .audio_samples = wav_samples,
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

/// CLI entrypoint for `ra8_emulator cluster ...`.
pub fn run(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8, out: *std.Io.Writer) !u8 {
    const cfg = try config.parse(argv);
    const summary = try execute(allocator, io, &cfg);
    try out.print(
        "cluster: {d} board(s), {d} quanta ({d} ns), {d} pcap pkt(s), {d} logic event(s), {d} wav sample(s)\n",
        .{
            summary.nodes_booted,
            summary.quanta_executed,
            summary.final_ns,
            summary.pcap_packets,
            summary.logic_events,
            summary.audio_samples,
        },
    );
    return 0;
}

// --- tests ---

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
