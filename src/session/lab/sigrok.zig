//! Sigrok Session (`.sr`) ZIP archive exporter (RA8EMU-1454, ADR 0004 D20).
//!
//! Pure `*std.Io.Writer` builder producing a valid Stored (method 0) ZIP
//! container with IEEE 802.3 CRC-32 checksums containing `version`, `metadata`,
//! and chunked `logic-1-1`, `logic-1-2`, ... packed digital bitmask samples
//! openable by PulseView and `sigrok-cli`. Zero host file I/O.
const std = @import("std");

const logic = @import("logic.zig");

pub const default_chunk_samples: usize = 65_536;

pub const Options = struct {
    sample_rate_hz: u64 = 1_000_000,
    /// Maximum samples to export (`0` exports the full capture across chunks).
    max_samples: usize = 0,
    /// Maximum samples stored per `logic-1-N` ZIP member chunk.
    chunk_samples: usize = default_chunk_samples,
    /// If `max_samples > 0` and the capture exceeds it, return `error.SampleLimitExceeded`
    /// instead of capping to `max_samples` (and reporting `Stats.truncated = true`).
    strict_limit: bool = false,
};

pub const Stats = struct {
    total_samples: usize,
    emitted_samples: usize,
    chunk_count: usize,
    truncated: bool,
};

const ZipEntry = struct {
    name: []const u8,
    data: []const u8,
    crc32: u32,
    local_offset: u32,
};

const ChunkBuf = struct {
    name: []u8,
    data: []u8,
};

const SamplePlan = struct {
    ns_per_sample: u64,
    total_samples: usize,
    emitted_samples: usize,
    chunk_samples: usize,
    chunk_count: usize,
    truncated: bool,
};

/// Export `rec` as a Sigrok `.sr` ZIP archive into `out`.
pub fn write(
    out: *std.Io.Writer,
    allocator: std.mem.Allocator,
    rec: *const logic.LogicRecorder,
    opts: Options,
) !void {
    _ = try writeWithStats(out, allocator, rec, opts);
}

/// Export `rec` as a Sigrok `.sr` ZIP archive into `out` and return sample/chunk stats.
pub fn writeWithStats(
    out: *std.Io.Writer,
    allocator: std.mem.Allocator,
    rec: *const logic.LogicRecorder,
    opts: Options,
) !Stats {
    const probe_count = rec.channel_count;
    if (probe_count == 0) return error.NoChannels;
    if (opts.sample_rate_hz == 0) return error.InvalidSampleRate;
    if (opts.chunk_samples == 0) return error.InvalidChunkSize;

    const unit_size: usize = (probe_count + 7) / 8;
    const order = try sortedTransitionIndices(allocator, rec);
    defer allocator.free(order);

    const last_ts = computeLastTimestamp(rec, order);
    const plan = try planSamples(last_ts, unit_size, opts);

    const metadata = try buildMetadata(allocator, rec, unit_size, opts.sample_rate_hz);
    defer allocator.free(metadata);

    const chunks = try buildLogicChunks(allocator, rec, order, unit_size, plan);
    defer freeChunks(allocator, chunks);

    const entries = try allocator.alloc(ZipEntry, 2 + chunks.len);
    defer allocator.free(entries);

    const version_data = "2\n";
    entries[0] = .{ .name = "version", .data = version_data, .crc32 = crc32(version_data), .local_offset = 0 };
    entries[1] = .{ .name = "metadata", .data = metadata, .crc32 = crc32(metadata), .local_offset = 0 };
    for (chunks, 0..) |chunk, idx| {
        entries[2 + idx] = .{ .name = chunk.name, .data = chunk.data, .crc32 = crc32(chunk.data), .local_offset = 0 };
    }
    try writeZipArchive(out, entries);

    return .{
        .total_samples = plan.total_samples,
        .emitted_samples = plan.emitted_samples,
        .chunk_count = plan.chunk_count,
        .truncated = plan.truncated,
    };
}

fn freeChunks(allocator: std.mem.Allocator, chunks: []ChunkBuf) void {
    for (chunks) |chunk| {
        allocator.free(chunk.name);
        allocator.free(chunk.data);
    }
    allocator.free(chunks);
}

fn sortedTransitionIndices(allocator: std.mem.Allocator, rec: *const logic.LogicRecorder) ![]usize {
    const order = try allocator.alloc(usize, rec.transitions.items.len);
    for (order, 0..) |*slot, idx| {
        slot.* = idx;
    }
    std.mem.sort(usize, order, rec, transitionIndexLess);
    return order;
}

fn transitionIndexLess(rec: *const logic.LogicRecorder, a: usize, b: usize) bool {
    const ta = rec.transitions.items[a].timestamp_ns;
    const tb = rec.transitions.items[b].timestamp_ns;
    if (ta != tb) return ta < tb;
    return a < b;
}

fn computeLastTimestamp(rec: *const logic.LogicRecorder, order: []const usize) u64 {
    if (order.len == 0) return rec.last_ts_ns;
    return @max(rec.last_ts_ns, rec.transitions.items[order[order.len - 1]].timestamp_ns);
}

fn planSamples(last_ts_ns: u64, unit_size: usize, opts: Options) !SamplePlan {
    const ns_per_sample: u64 = @max(std.time.ns_per_s / opts.sample_rate_hz, 1);
    const needed_u64 = @max((last_ts_ns / ns_per_sample) +| 1, 1);

    var truncated = false;
    var emitted_u64 = needed_u64;
    if (opts.max_samples > 0 and needed_u64 > @as(u64, opts.max_samples)) {
        if (opts.strict_limit) return error.SampleLimitExceeded;
        emitted_u64 = opts.max_samples;
        truncated = true;
    }
    const total_samples = std.math.cast(usize, needed_u64) orelse std.math.maxInt(usize);
    const emitted_samples = std.math.cast(usize, emitted_u64) orelse return error.ArchiveTooLarge;
    const total_bytes = std.math.mul(usize, emitted_samples, unit_size) catch return error.ArchiveTooLarge;
    if (total_bytes > std.math.maxInt(u32)) return error.ArchiveTooLarge;

    const chunk_count = (emitted_samples + opts.chunk_samples - 1) / opts.chunk_samples;
    if (chunk_count > std.math.maxInt(u16) - 2) return error.ArchiveTooLarge;

    return .{
        .ns_per_sample = ns_per_sample,
        .total_samples = total_samples,
        .emitted_samples = emitted_samples,
        .chunk_samples = opts.chunk_samples,
        .chunk_count = chunk_count,
        .truncated = truncated,
    };
}

fn buildMetadata(
    allocator: std.mem.Allocator,
    rec: *const logic.LogicRecorder,
    unit_size: usize,
    sample_rate_hz: u64,
) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(allocator);
    errdefer buf.deinit();
    const w = &buf.writer;
    try w.writeAll("[global]\nsigrok version=0.5.2\n\n[device 1]\ncapturefile=logic-1\n");
    try w.print("total probes={d}\n", .{rec.channel_count});
    try w.print("samplerate={d} Hz\n", .{sample_rate_hz});
    try w.writeAll("total analog=0\n");
    try w.print("unitsize={d}\n", .{unit_size});
    for (rec.channelSlice(), 0..) |*ch, idx| {
        try w.print("probe{d}={s}\n", .{ idx + 1, ch.name() });
    }
    return try buf.toOwnedSlice();
}

fn buildLogicChunks(
    allocator: std.mem.Allocator,
    rec: *const logic.LogicRecorder,
    order: []const usize,
    unit_size: usize,
    plan: SamplePlan,
) ![]ChunkBuf {
    const chunks = try allocator.alloc(ChunkBuf, plan.chunk_count);
    var built: usize = 0;
    errdefer freeChunks(allocator, chunks[0..built]);

    const state = try allocator.alloc(u8, unit_size);
    defer allocator.free(state);
    initProbeState(state, rec);

    var ev_pos: usize = 0;
    var sample_idx: usize = 0;
    while (built < plan.chunk_count) : (built += 1) {
        const count = @min(plan.chunk_samples, plan.emitted_samples - sample_idx);
        const name = try std.fmt.allocPrint(allocator, "logic-1-{d}", .{built + 1});
        errdefer allocator.free(name);
        const data = try fillChunk(
            allocator,
            rec,
            order,
            &ev_pos,
            state,
            unit_size,
            sample_idx,
            count,
            plan.ns_per_sample,
        );
        chunks[built] = .{ .name = name, .data = data };
        sample_idx += count;
    }
    return chunks;
}

fn fillChunk(
    allocator: std.mem.Allocator,
    rec: *const logic.LogicRecorder,
    order: []const usize,
    ev_pos: *usize,
    state: []u8,
    unit_size: usize,
    start_sample: usize,
    count: usize,
    ns_per_sample: u64,
) ![]u8 {
    const bytes = std.math.mul(usize, count, unit_size) catch return error.ArchiveTooLarge;
    const out = try allocator.alloc(u8, bytes);
    errdefer allocator.free(out);

    var local: usize = 0;
    while (local < count) : (local += 1) {
        const sample_ts = @as(u64, start_sample + local) *| ns_per_sample;
        advanceEvents(rec, order, ev_pos, state, sample_ts);
        @memcpy(out[local * unit_size ..][0..unit_size], state);
    }
    return out;
}

fn advanceEvents(
    rec: *const logic.LogicRecorder,
    order: []const usize,
    ev_pos: *usize,
    state: []u8,
    sample_ts: u64,
) void {
    while (ev_pos.* < order.len) : (ev_pos.* += 1) {
        const ev = rec.transitions.items[order[ev_pos.*]];
        if (ev.timestamp_ns > sample_ts) break;
        setProbeBit(state, ev.channel_id, (ev.value & 1) != 0);
    }
}

fn initProbeState(state: []u8, rec: *const logic.LogicRecorder) void {
    @memset(state, 0);
    for (rec.channelSlice(), 0..) |*ch, idx| {
        setProbeBit(state, idx, (ch.initial_value & 1) != 0);
    }
}

fn setProbeBit(state: []u8, channel_id: usize, high: bool) void {
    const byte_idx = channel_id / 8;
    if (byte_idx >= state.len) return;
    const mask: u8 = @as(u8, 1) << @intCast(channel_id % 8);
    if (high) {
        state[byte_idx] |= mask;
    } else {
        state[byte_idx] &= ~mask;
    }
}

fn addU32(base: u32, header: usize, extra: usize) error{ArchiveTooLarge}!u32 {
    const span = std.math.add(usize, header, extra) catch return error.ArchiveTooLarge;
    const delta = std.math.cast(u32, span) orelse return error.ArchiveTooLarge;
    return std.math.add(u32, base, delta) catch return error.ArchiveTooLarge;
}

fn crc32(data: []const u8) u32 {
    return std.hash.Crc32.hash(data);
}

fn writeZipArchive(out: *std.Io.Writer, entries: []ZipEntry) !void {
    var offset: u32 = 0;
    for (entries) |*entry| {
        entry.local_offset = offset;
        try writeLocalFileHeader(out, entry);
        try out.writeAll(entry.name);
        try out.writeAll(entry.data);
        const local_head = std.math.add(usize, 30, entry.name.len) catch return error.ArchiveTooLarge;
        offset = try addU32(offset, local_head, entry.data.len);
    }
    const cd_offset = offset;
    var cd_size: u32 = 0;
    for (entries) |*entry| {
        try writeCentralEntry(out, entry);
        try out.writeAll(entry.name);
        cd_size = try addU32(cd_size, 46, entry.name.len);
    }
    try writeEndOfCentral(out, @intCast(entries.len), cd_size, cd_offset);
}

fn writeLocalFileHeader(out: *std.Io.Writer, entry: *const ZipEntry) !void {
    try out.writeInt(u32, 0x0403_4B50, .little);
    try out.writeInt(u16, 20, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u32, entry.crc32, .little);
    try out.writeInt(u32, @intCast(entry.data.len), .little);
    try out.writeInt(u32, @intCast(entry.data.len), .little);
    try out.writeInt(u16, @intCast(entry.name.len), .little);
    try out.writeInt(u16, 0, .little);
}

fn writeCentralEntry(out: *std.Io.Writer, entry: *const ZipEntry) !void {
    try out.writeInt(u32, 0x0201_4B50, .little);
    try out.writeInt(u16, 20, .little);
    try out.writeInt(u16, 20, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u32, entry.crc32, .little);
    try out.writeInt(u32, @intCast(entry.data.len), .little);
    try out.writeInt(u32, @intCast(entry.data.len), .little);
    try out.writeInt(u16, @intCast(entry.name.len), .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u32, 0, .little);
    try out.writeInt(u32, entry.local_offset, .little);
}

fn writeEndOfCentral(out: *std.Io.Writer, count: u16, cd_size: u32, cd_offset: u32) !void {
    try out.writeInt(u32, 0x0605_4B50, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, 0, .little);
    try out.writeInt(u16, count, .little);
    try out.writeInt(u16, count, .little);
    try out.writeInt(u32, cd_size, .little);
    try out.writeInt(u32, cd_offset, .little);
    try out.writeInt(u16, 0, .little);
}

test "sigrok writer emits valid .sr ZIP with version, metadata, and logic-1-1" {
    const alloc = std.testing.allocator;
    var rec: logic.LogicRecorder = .{};
    defer rec.deinit(alloc);

    const p0 = try rec.addChannel("SCK", .spi, 1, 0);
    const p1 = try rec.addChannel("SDO", .spi, 1, 1);
    try rec.recordPin(alloc, 1000, p0, true);
    try rec.recordPin(alloc, 2000, p1, false);
    try rec.recordPin(alloc, 3000, p0, false);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try write(&out.writer, alloc, &rec, .{ .sample_rate_hz = 1_000_000 });
    const bytes = out.written();

    try std.testing.expectEqual(@as(u32, 0x0605_4B50), std.mem.readInt(u32, bytes[bytes.len - 22 ..][0..4], .little));
    const version = try findZipEntry(bytes, "version");
    try std.testing.expectEqualStrings("2\n", version);

    const meta = try findZipEntry(bytes, "metadata");
    try std.testing.expect(std.mem.indexOf(u8, meta, "total probes=2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, meta, "samplerate=1000000 Hz\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, meta, "probe1=SCK\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, meta, "probe2=SDO\n") != null);

    const samples = try findZipEntry(bytes, "logic-1-1");
    try std.testing.expectEqualSlices(u8, &.{ 0b10, 0b11, 0b01, 0b00 }, samples);
}

test "sigrok sorts out-of-order transitions before resampling" {
    const alloc = std.testing.allocator;
    var rec: logic.LogicRecorder = .{};
    defer rec.deinit(alloc);

    const ch0 = try rec.addChannel("A", .uart, 1, 0);
    const ch1 = try rec.addChannel("B", .uart, 1, 0);
    // Append transitions intentionally out of chronological order
    try rec.transitions.append(alloc, .{ .timestamp_ns = 3000, .channel_id = ch0, .value = 0 });
    try rec.transitions.append(alloc, .{ .timestamp_ns = 1000, .channel_id = ch0, .value = 1 });
    try rec.transitions.append(alloc, .{ .timestamp_ns = 2000, .channel_id = ch1, .value = 1 });
    rec.last_ts_ns = 3000;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try write(&out.writer, alloc, &rec, .{ .sample_rate_hz = 1_000_000 });
    const samples = try findZipEntry(out.written(), "logic-1-1");
    try std.testing.expectEqualSlices(u8, &.{ 0b00, 0b01, 0b11, 0b10 }, samples);
}

test "sigrok chunks captures past 65536 samples without silent truncation and reports explicit limits" {
    const alloc = std.testing.allocator;
    var rec: logic.LogicRecorder = .{};
    defer rec.deinit(alloc);

    const ch = try rec.addChannel("PULSE", .gpio, 1, 0);
    try rec.recordPin(alloc, 100_000_000, ch, true); // 100 ms -> 100,001 samples at 1 MHz

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const stats = try writeWithStats(&out.writer, alloc, &rec, .{ .sample_rate_hz = 1_000_000 });
    try std.testing.expectEqual(@as(usize, 100_001), stats.total_samples);
    try std.testing.expectEqual(@as(usize, 100_001), stats.emitted_samples);
    try std.testing.expectEqual(@as(usize, 2), stats.chunk_count);
    try std.testing.expect(!stats.truncated);

    const c1 = try findZipEntry(out.written(), "logic-1-1");
    const c2 = try findZipEntry(out.written(), "logic-1-2");
    try std.testing.expectEqual(@as(usize, 65_536), c1.len);
    try std.testing.expectEqual(@as(usize, 34_465), c2.len);
    try std.testing.expectEqual(@as(u8, 0), c1[0]);
    try std.testing.expectEqual(@as(u8, 1), c2[c2.len - 1]);

    // Explicit max_samples reports truncation via writeWithStats and rejects when strict_limit is set
    var capped: std.Io.Writer.Allocating = .init(alloc);
    defer capped.deinit();
    try std.testing.expectError(
        error.SampleLimitExceeded,
        write(&capped.writer, alloc, &rec, .{
            .sample_rate_hz = 1_000_000,
            .max_samples = 1000,
            .strict_limit = true,
        }),
    );
    const trunc_stats = try writeWithStats(&capped.writer, alloc, &rec, .{
        .sample_rate_hz = 1_000_000,
        .max_samples = 1000,
    });
    try std.testing.expect(trunc_stats.truncated);
    try std.testing.expectEqual(@as(usize, 1000), trunc_stats.emitted_samples);
}

test "sigrok setProbeBit handles channels at and above 64 without u64 truncation" {
    var state: [16]u8 = @splat(0); // 128 channels
    setProbeBit(&state, 0, true);
    setProbeBit(&state, 63, true);
    setProbeBit(&state, 64, true);
    setProbeBit(&state, 127, true);
    try std.testing.expectEqual(@as(u8, 0x01), state[0]);
    try std.testing.expectEqual(@as(u8, 0x80), state[7]);
    try std.testing.expectEqual(@as(u8, 0x01), state[8]);
    try std.testing.expectEqual(@as(u8, 0x80), state[15]);
    setProbeBit(&state, 64, false);
    try std.testing.expectEqual(@as(u8, 0x00), state[8]);
}

fn findZipEntry(archive: []const u8, wanted_name: []const u8) ![]const u8 {
    var pos: usize = 0;
    while (pos + 30 <= archive.len) {
        const sig = std.mem.readInt(u32, archive[pos..][0..4], .little);
        if (sig != 0x0403_4B50) break;
        const expected_crc = std.mem.readInt(u32, archive[pos + 14 ..][0..4], .little);
        const data_len = std.mem.readInt(u32, archive[pos + 18 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, archive[pos + 26 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, archive[pos + 28 ..][0..2], .little);
        const name_start = pos + 30;
        const data_start = name_start + name_len + extra_len;
        const name = archive[name_start .. name_start + name_len];
        const data = archive[data_start .. data_start + data_len];
        try std.testing.expectEqual(expected_crc, crc32(data));
        if (std.mem.eql(u8, name, wanted_name)) return data;
        pos = data_start + data_len;
    }
    return error.EntryNotFound;
}
