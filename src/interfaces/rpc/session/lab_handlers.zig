//! Session RPC Virtual Lab handlers (`lab_logic_snapshot` = 0x01AD, `lab_audio_poll` = 0x01AE).
//!
//! `lab_logic_snapshot` (0x01AD) exports deterministic pin/bus transitions from the
//! active `ra8_session.lab.logic.LogicRecorder` as either compact JSON (default,
//! for remote RPC waveform rendering) or IEEE 1364 VCD text.
//!
//! `lab_audio_poll` (0x01AE) streams interleaved signed 16-bit little-endian PCM
//! chunks from the emulated I2S/SSIE/DAC `ra8_session.lab.audio_ring.AudioRing`
//! using stateless `since_seq` cursors for remote RPC WebAudio playback.
const std = @import("std");

const handlers = @import("handlers.zig");
const lifecycle = @import("lifecycle.zig");
const observer_guard = @import("observer_guard.zig");
const proto = @import("rpc.zig");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");

const lab = ra8_session.lab;

/// Wire payload format selector for `lab_logic_snapshot` (`0x01AD`).
pub const LogicFormat = enum(u8) {
    json = 0,
    vcd = 1,
};

/// Request payload for `lab_logic_snapshot` (`0x01AD`).
pub const LogicSnapshotArgs = struct {
    since_ns: u64,
    until_ns: u64,
    max_events: u32,
    format: LogicFormat,
};

/// Reply payload for `lab_logic_snapshot` (`0x01AD`).
pub const LogicSnapshotReply = struct {
    format: LogicFormat,
    now_ns: u64,
    total_events: u64,
    returned_events: u32,
    truncated: u8,
    data: []const u8,

    pub const max_len = .{ .data = proto.max_payload - 64 };
};

/// Request payload for `lab_audio_poll` (`0x01AE`).
pub const AudioPollArgs = struct {
    since_seq: u64,
    max_samples: u32,
};

/// Reply payload for `lab_audio_poll` (`0x01AE`).
pub const AudioPollReply = struct {
    sample_rate: u32,
    channels: u8,
    bits_per_sample: u8,
    next_seq: u64,
    dropped_samples: u64,
    pcm_le16: []const u8,

    pub const max_len = .{ .pcm_le16 = proto.max_payload - 64 };
};

pub const LogicOutcome = rpc.Outcome(LogicSnapshotReply);
pub const AudioOutcome = rpc.Outcome(AudioPollReply);

/// Per-session hook providing read-only access to virtual lab recorders.
pub const Lab = struct {
    context: *anyopaque,
    logicFn: ?*const fn (*anyopaque) ?*const lab.logic.LogicRecorder = null,
    audioFn: ?*const fn (*anyopaque) ?*const lab.audio_ring.AudioRing = null,
};

/// Route table entries registered in `server.zig`.
pub const routes = .{
    .{ @backingInt(proto.Method.lab_logic_snapshot), lifecycle.guard(.lab_logic_snapshot, logicSnapshot) },
    .{ @backingInt(proto.Method.lab_audio_poll), lifecycle.guard(.lab_audio_poll, audioPoll) },
};

/// `lab_logic_snapshot` (`0x01AD`): return recorded logic waveforms as JSON or VCD.
pub fn logicSnapshot(context: *handlers.Context, args: LogicSnapshotArgs) LogicOutcome {
    const hook = context.lab orelse return refuseLogic(handlers.app_codes.refused);
    const get_rec = hook.logicFn orelse return refuseLogic(handlers.app_codes.refused);
    const rec = get_rec(hook.context) orelse return refuseLogic(handlers.app_codes.refused);

    const room = @min(context.scratch.len, LogicSnapshotReply.max_len.data);
    var writer: std.Io.Writer = .fixed(context.scratch[0..room]);

    if (args.format == .vcd) {
        const vcd_stats = writeFilteredVcd(&writer, room, rec, args) catch |err| {
            const code = if (err == error.WriteFailed) handlers.app_codes.too_long else handlers.app_codes.refused;
            return refuseLogic(code);
        };
        return .{ .ok = .{
            .format = .vcd,
            .now_ns = rec.last_ts_ns,
            .total_events = rec.total_recorded,
            .returned_events = vcd_stats.returned,
            .truncated = @intFromBool(vcd_stats.truncated),
            .data = writer.buffered(),
        } };
    }

    const stats = rec.writeSnapshotJson(&writer, args.since_ns, args.until_ns, args.max_events) catch |err| {
        const code = if (err == error.WriteFailed) handlers.app_codes.too_long else handlers.app_codes.refused;
        return refuseLogic(code);
    };
    return .{ .ok = .{
        .format = .json,
        .now_ns = stats.now_ns,
        .total_events = stats.total_events,
        .returned_events = stats.returned_events,
        .truncated = @intFromBool(stats.truncated),
        .data = writer.buffered(),
    } };
}

/// `lab_audio_poll` (`0x01AE`): poll signed 16-bit LE PCM chunks since `since_seq`.
pub fn audioPoll(context: *handlers.Context, args: AudioPollArgs) AudioOutcome {
    const hook = context.lab orelse return refuseAudio(handlers.app_codes.refused);
    const get_ring = hook.audioFn orelse return refuseAudio(handlers.app_codes.refused);
    const ring = get_ring(hook.context) orelse return refuseAudio(handlers.app_codes.refused);

    const max_bytes = @min(context.scratch.len, AudioPollReply.max_len.pcm_le16);
    const max_by_buf: usize = max_bytes / 2;
    const requested: usize = if (args.max_samples == 0) 4096 else @as(usize, args.max_samples);
    const want: usize = @min(requested, @min(max_by_buf, lab.audio_ring.ring_capacity));

    var tmp: [4096]i16 = undefined;
    var written_samples: usize = 0;
    var cursor = args.since_seq;
    var total_dropped: u64 = 0;

    while (written_samples < want) {
        const chunk = @min(tmp.len, want - written_samples);
        const res = ring.pollSince(cursor, tmp[0..chunk]);
        if (written_samples == 0) total_dropped = res.dropped_samples;
        if (res.samples_written == 0) {
            cursor = res.next_seq;
            break;
        }
        for (tmp[0..res.samples_written], 0..) |sample, idx| {
            const off = (written_samples + idx) * 2;
            std.mem.writeInt(i16, context.scratch[off..][0..2], sample, .little);
        }
        written_samples += res.samples_written;
        cursor = res.next_seq;
        if (res.samples_written < chunk) break;
    }

    return .{ .ok = .{
        .sample_rate = ring.sample_rate,
        .channels = ring.channels,
        .bits_per_sample = 16,
        .next_seq = cursor,
        .dropped_samples = total_dropped,
        .pcm_le16 = context.scratch[0 .. written_samples * 2],
    } };
}

fn refuseLogic(code: u16) LogicOutcome {
    return .{ .err = @fromBackingInt(@intCast(code)) };
}

fn refuseAudio(code: u16) AudioOutcome {
    return .{ .err = @fromBackingInt(@intCast(code)) };
}

const VcdStats = struct { returned: u32 = 0, truncated: bool = false };

fn writeFilteredVcd(
    out: *std.Io.Writer,
    room: usize,
    rec: *const lab.logic.LogicRecorder,
    args: LogicSnapshotArgs,
) !VcdStats {
    try out.writeAll("$version ra8-emulator virtual lab $end\n$timescale 1ns $end\n$scope module ra8_lab $end\n");
    var id_buf: [4]u8 = undefined;
    const channels = rec.channelSlice();
    for (channels) |*ch| {
        try out.print("$var wire {d} {s} {s} $end\n", .{ ch.width, formatVcdId(ch.id, &id_buf), ch.name() });
    }
    try out.writeAll("$upscope $end\n$enddefinitions $end\n$dumpvars\n");
    var initial: [@typeInfo(@TypeOf(rec.channels)).array.len]u32 = @splat(0);
    for (channels) |*ch| {
        initial[ch.id] = ch.initial_value;
    }
    for (rec.transitions.items) |ev| {
        if (ev.timestamp_ns >= args.since_ns) break;
        if (ev.channel_id < rec.channel_count) initial[ev.channel_id] = ev.value;
    }
    for (channels) |*ch| {
        try writeVcdChange(out, ch.id, ch.width, initial[ch.id]);
    }
    try out.writeAll("$end\n");
    return writeVcdEvents(out, room, rec, args);
}

fn writeVcdEvents(
    out: *std.Io.Writer,
    room: usize,
    rec: *const lab.logic.LogicRecorder,
    args: LogicSnapshotArgs,
) !VcdStats {
    var stats: VcdStats = .{};
    var last_ts: ?u64 = null;
    for (rec.transitions.items) |ev| {
        if (ev.timestamp_ns < args.since_ns) continue;
        if (args.until_ns != 0 and ev.timestamp_ns > args.until_ns) break;
        if (args.max_events != 0 and stats.returned >= args.max_events) {
            stats.truncated = true;
            break;
        }
        if (ev.channel_id >= rec.channel_count) continue;
        const wrote = try appendVcdEvent(out, room, &last_ts, ev, rec.channels[ev.channel_id].width);
        if (!wrote) {
            stats.truncated = true;
            break;
        }
        last_ts = ev.timestamp_ns;
        stats.returned += 1;
    }
    return stats;
}

fn appendVcdEvent(
    out: *std.Io.Writer,
    room: usize,
    last_ts: *?u64,
    ev: anytype,
    width: u8,
) !bool {
    var chunk_buf: [96]u8 = undefined;
    var cw: std.Io.Writer = .fixed(&chunk_buf);
    if (last_ts.* == null or last_ts.*.? != ev.timestamp_ns) try cw.print("#{d}\n", .{ev.timestamp_ns});
    try writeVcdChange(&cw, ev.channel_id, width, ev.value);
    const chunk = cw.buffered();
    if (out.end + chunk.len > room) return false;
    try out.writeAll(chunk);
    return true;
}

fn formatVcdId(index: usize, buf: *[4]u8) []const u8 {
    var n = index;
    var tmp: [4]u8 = undefined;
    var len: usize = 0;
    while (len < tmp.len) {
        tmp[len] = @as(u8, '!') + @as(u8, @intCast(n % 94));
        len += 1;
        if (n < 94) break;
        n = (n / 94) - 1;
    }
    for (0..len) |i| {
        buf[i] = tmp[len - 1 - i];
    }
    return buf[0..len];
}

fn writeVcdChange(out: *std.Io.Writer, channel_id: u16, width: u8, value: u32) !void {
    var id_buf: [4]u8 = undefined;
    const code = formatVcdId(channel_id, &id_buf);
    if (width == 1) {
        const bit: u8 = if ((value & 1) != 0) '1' else '0';
        try out.print("{c}{s}\n", .{ bit, code });
        return;
    }
    try out.writeByte('b');
    var bit_pos: u8 = std.math.clamp(width, 1, 32);
    while (bit_pos > 0) {
        bit_pos -= 1;
        const shift: u5 = @intCast(bit_pos);
        try out.writeByte(if (((value >> shift) & 1) != 0) '1' else '0');
    }
    try out.print(" {s}\n", .{code});
}

test "lab opcodes 0x01AD and 0x01AE are registered in server routes and observer guard" {
    try std.testing.expectEqual(@as(u16, 0x01AD), @backingInt(proto.Method.lab_logic_snapshot));
    try std.testing.expectEqual(@as(u16, 0x01AE), @backingInt(proto.Method.lab_audio_poll));
    try std.testing.expect(observer_guard.isReadOnlyMethod(0x01AD));
    try std.testing.expect(observer_guard.isReadOnlyMethod(0x01AE));

    var found_logic = false;
    var found_audio = false;
    inline for (session_server.routes) |route| {
        if (route[0] == @backingInt(proto.Method.lab_logic_snapshot)) found_logic = true;
        if (route[0] == @backingInt(proto.Method.lab_audio_poll)) found_audio = true;
    }
    try std.testing.expect(found_logic);
    try std.testing.expect(found_audio);
}

test "lab_logic_snapshot returns valid JSON and VCD payloads and round-trips on wire" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{};
    defer harness.recorder.deinit(alloc);

    const ch = try harness.recorder.addChannel("SPI0_SCK", .spi, 1, 0);
    try harness.recorder.recordPin(alloc, 100, ch, true);
    try harness.recorder.recordPin(alloc, 200, ch, false);

    var scratch: [4096]u8 = undefined;
    var ctx: handlers.Context = .{ .scratch = &scratch, .gpa = alloc, .lab = harness.hook() };

    const json_reply = switch (logicSnapshot(&ctx, .{ .since_ns = 0, .until_ns = 0, .max_events = 64, .format = .json })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(LogicFormat.json, json_reply.format);
    try std.testing.expectEqual(@as(u32, 2), json_reply.returned_events);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_reply.data, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed.value.object.get("schema_version").?.integer);

    const vcd_reply = switch (logicSnapshot(&ctx, .{ .since_ns = 0, .until_ns = 0, .max_events = 64, .format = .vcd })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(LogicFormat.vcd, vcd_reply.format);
    try std.testing.expect(std.mem.indexOf(u8, vcd_reply.data, "SPI0_SCK") != null);

    var wire_buf: [4096]u8 = undefined;
    const enc = try proto.encode(LogicSnapshotReply, vcd_reply, &wire_buf);
    const dec = try proto.decode(LogicSnapshotReply, enc);
    try std.testing.expectEqualDeep(vcd_reply, dec);
}

test "lab_audio_poll streams PCM chunks incrementally and round-trips on wire" {
    var harness: Harness = .{};
    harness.audio.pushSamples(&.{ 1000, -1000, 2000, -2000 });

    var scratch: [4096]u8 = undefined;
    var ctx: handlers.Context = .{ .scratch = &scratch, .gpa = std.testing.allocator, .lab = harness.hook() };

    const r1 = switch (audioPoll(&ctx, .{ .since_seq = 0, .max_samples = 2 })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u32, 48_000), r1.sample_rate);
    try std.testing.expectEqual(@as(u8, 2), r1.channels);
    try std.testing.expectEqual(@as(u8, 16), r1.bits_per_sample);
    try std.testing.expectEqual(@as(u64, 2), r1.next_seq);
    try std.testing.expectEqual(@as(usize, 4), r1.pcm_le16.len);
    try std.testing.expectEqual(@as(i16, 1000), std.mem.readInt(i16, r1.pcm_le16[0..2], .little));
    try std.testing.expectEqual(@as(i16, -1000), std.mem.readInt(i16, r1.pcm_le16[2..4], .little));

    var wire_buf: [512]u8 = undefined;
    const enc = try proto.encode(AudioPollReply, r1, &wire_buf);
    const dec = try proto.decode(AudioPollReply, enc);
    try std.testing.expectEqualDeep(r1, dec);

    const r2 = switch (audioPoll(&ctx, .{ .since_seq = r1.next_seq, .max_samples = 16 })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u64, 4), r2.next_seq);
    try std.testing.expectEqual(@as(usize, 4), r2.pcm_le16.len);
}

const Harness = struct {
    recorder: lab.logic.LogicRecorder = .{},
    audio: lab.audio_ring.AudioRing = lab.audio_ring.AudioRing.init(48_000, 2),

    fn hook(self: *Harness) Lab {
        return .{
            .context = self,
            .logicFn = getLogic,
            .audioFn = getAudio,
        };
    }

    fn getLogic(ctx: *anyopaque) ?*const lab.logic.LogicRecorder {
        const self: *Harness = @ptrCast(@alignCast(ctx));
        return &self.recorder;
    }

    fn getAudio(ctx: *anyopaque) ?*const lab.audio_ring.AudioRing {
        const self: *Harness = @ptrCast(@alignCast(ctx));
        return &self.audio;
    }
};

test "RA8EMU-1713: VCD export honors since_ns, until_ns, max_events and truncates cleanly instead of TooLong" {
    const alloc = std.testing.allocator;
    var harness: Harness = .{};
    defer harness.recorder.deinit(alloc);

    const ch = try harness.recorder.addChannel("GPIO0", .gpio, 1, 0);
    for (0..50) |i| {
        try harness.recorder.recordPin(alloc, @as(u64, @intCast(i + 1)) * 100, ch, (i & 1) == 0);
    }

    var scratch: [4096]u8 = undefined;
    var ctx: handlers.Context = .{ .scratch = &scratch, .gpa = alloc, .lab = harness.hook() };

    const windowed = switch (logicSnapshot(&ctx, .{ .since_ns = 500, .until_ns = 900, .max_events = 3, .format = .vcd })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u32, 3), windowed.returned_events);
    try std.testing.expectEqual(@as(u8, 1), windowed.truncated);
    try std.testing.expect(std.mem.indexOf(u8, windowed.data, "#500\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, windowed.data, "#100\n") == null);

    var tight: [220]u8 = undefined;
    var tight_ctx: handlers.Context = .{ .scratch = &tight, .gpa = alloc, .lab = harness.hook() };
    const bounded = switch (logicSnapshot(&tight_ctx, .{ .since_ns = 0, .until_ns = 0, .max_events = 0, .format = .vcd })) {
        .ok => |val| val,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(u8, 1), bounded.truncated);
    try std.testing.expect(bounded.returned_events < 50);
}
