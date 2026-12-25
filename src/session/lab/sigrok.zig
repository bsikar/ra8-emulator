//! Sigrok Session (`.sr`) ZIP archive exporter (RA8EMU-1454, ADR 0004 D20).
//!
//! Pure `*std.Io.Writer` builder producing a valid Stored (method 0) ZIP
//! container with IEEE 802.3 CRC-32 checksums containing `version`, `metadata`,
//! and `logic-1-1` packed digital bitmask samples openable by PulseView and
//! `sigrok-cli`. Zero host file I/O.
const std = @import("std");

const logic = @import("logic.zig");

pub const Options = struct {
    sample_rate_hz: u64 = 1_000_000,
    max_samples: usize = 65536,
};

const ZipEntry = struct {
    name: []const u8,
    data: []const u8,
    crc32: u32,
    local_offset: u32,
};

/// Export `rec` as a Sigrok `.sr` ZIP archive into `out`.
pub fn write(
    out: *std.Io.Writer,
    allocator: std.mem.Allocator,
    rec: *const logic.LogicRecorder,
    opts: Options,
) !void {
    const probe_count = rec.channel_count;
    if (probe_count == 0) return error.NoChannels;
    if (opts.sample_rate_hz == 0) return error.InvalidSampleRate;

    const unit_size: usize = (probe_count + 7) / 8;
    const metadata = try buildMetadata(allocator, rec, unit_size, opts.sample_rate_hz);
    defer allocator.free(metadata);

    const logic_bytes = try buildLogicSamples(allocator, rec, unit_size, opts);
    defer allocator.free(logic_bytes);

    const version_data = "2\n";
    var entries = [_]ZipEntry{
        .{ .name = "version", .data = version_data, .crc32 = crc32(version_data), .local_offset = 0 },
        .{ .name = "metadata", .data = metadata, .crc32 = crc32(metadata), .local_offset = 0 },
        .{ .name = "logic-1-1", .data = logic_bytes, .crc32 = crc32(logic_bytes), .local_offset = 0 },
    };
    try writeZipArchive(out, &entries);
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

fn buildLogicSamples(
    allocator: std.mem.Allocator,
    rec: *const logic.LogicRecorder,
    unit_size: usize,
    opts: Options,
) ![]u8 {
    const ns_per_sample: u64 = @max(std.time.ns_per_s / opts.sample_rate_hz, 1);
    const needed_samples: usize = @intCast(@min(
        (rec.last_ts_ns / ns_per_sample) +| 1,
        @as(u64, opts.max_samples),
    ));
    const total_samples: usize = @max(needed_samples, 1);
    const total_bytes = std.math.mul(usize, total_samples, unit_size) catch return error.OutOfMemory;
    const out = try allocator.alloc(u8, total_bytes);
    errdefer allocator.free(out);

    var state_mask: u64 = 0;
    for (rec.channelSlice(), 0..) |*ch, idx| {
        if (idx < 64 and (ch.initial_value & 1) != 0) {
            state_mask |= (@as(u64, 1) << @intCast(idx));
        }
    }

    var ev_idx: usize = 0;
    var sample_idx: usize = 0;
    while (sample_idx < total_samples) : (sample_idx += 1) {
        const sample_ts = @as(u64, sample_idx) *| ns_per_sample;
        while (ev_idx < rec.transitions.items.len and rec.transitions.items[ev_idx].timestamp_ns <= sample_ts) {
            const ev = rec.transitions.items[ev_idx];
            applyTransition(&state_mask, ev.channel_id, ev.value);
            ev_idx += 1;
        }
        packUnit(out[sample_idx * unit_size ..][0..unit_size], state_mask);
    }
    return out;
}

fn applyTransition(state_mask: *u64, channel_id: u16, value: u32) void {
    if (channel_id >= 64) return;
    const bit: u64 = @as(u64, 1) << @intCast(channel_id);
    if ((value & 1) != 0) {
        state_mask.* |= bit;
    } else {
        state_mask.* &= ~bit;
    }
}

fn addU32(base: u32, header: usize, extra: usize) error{ArchiveTooLarge}!u32 {
    const span = std.math.add(usize, header, extra) catch return error.ArchiveTooLarge;
    const delta = std.math.cast(u32, span) orelse return error.ArchiveTooLarge;
    return std.math.add(u32, base, delta) catch return error.ArchiveTooLarge;
}

fn packUnit(dst: []u8, mask: u64) void {
    for (dst, 0..) |*b, byte_idx| {
        b.* = @truncate(mask >> @intCast(byte_idx * 8));
    }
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
