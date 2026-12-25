//! The SSIE's transmit stream as a PCM WAV (RA8EMU-647, for `--audio-out`,
//! RA8EMU-570).
//!
//! A Recorder takes each sample the SSIE shifts out together with the virtual
//! time it left, and lays it in the slot that time names: elapsed time times
//! rate times channels, counted from the first sample. Slots the stream
//! skipped because the FIFO ran dry are written as silence, padded to a whole
//! frame, so the file runs as long as the run did and an underrun can be heard
//! where it happened. A sample that turns up early for its slot goes where the
//! stream already is. The FIFO drained faster than the frame clock, and the
//! model does not pace it, so moving the sample later would invent timing.
//!
//! Each sample is one SSIFTDR word, and the WAV keeps its low `bits` bits,
//! little-endian. Whether the word is left- or right-justified depends on the
//! SSIE configuration, so the tap that feeds this (RA8EMU-648) shifts the word
//! before it gets here.
const std = @import("std");

const ns_per_s: u128 = std.time.ns_per_s;
const header_len: u32 = 44;

/// What the stream is: frames per second, bits per sample, interleaved
/// channels. 8-bit WAV is unsigned while SSIE samples are signed, so it is
/// refused rather than converted.
pub const Format = struct {
    rate: u32,
    bits: u16,
    channels: u16,

    pub fn valid(self: Format) bool {
        const width = self.bits == 16 or self.bits == 24 or self.bits == 32;
        if (!width or self.rate == 0 or self.channels == 0) return false;
        const align_bytes = std.math.mul(u16, self.bytesPerSample(), self.channels) catch return false;
        _ = std.math.mul(u32, self.rate, align_bytes) catch return false;
        return true;
    }

    pub fn bytesPerSample(self: Format) u16 {
        return self.bits / 8;
    }

    pub fn blockAlign(self: Format) u16 {
        return self.bytesPerSample() * self.channels;
    }
};

pub const Error = error{ BadFormat, TooLong } || std.mem.Allocator.Error;

pub const Recorder = struct {
    format: Format,
    samples: std.ArrayListUnmanaged(u32) = .empty,
    /// Virtual time of the first sample. Slot 0 belongs to it.
    start_ns: ?u64 = null,
    /// Silent samples written where the stream underran.
    silent: u64 = 0,

    pub fn init(format: Format) Error!Recorder {
        if (!format.valid()) return error.BadFormat;
        return .{ .format = format };
    }

    pub fn deinit(self: *Recorder, allocator: std.mem.Allocator) void {
        self.samples.deinit(allocator);
        self.* = undefined;
    }

    /// One sample shifted out at `now_ns` (virtual).
    pub fn push(self: *Recorder, allocator: std.mem.Allocator, now_ns: u64, sample: u32) Error!void {
        const start = self.start_ns orelse now_ns;
        self.start_ns = start;
        const due = self.slot(now_ns -| start);
        const frame_start = due - due % self.format.channels;
        while (self.samples.items.len < frame_start) {
            try self.samples.append(allocator, 0);
            self.silent += 1;
        }
        try self.samples.append(allocator, sample);
    }

    /// The sample index `elapsed_ns` names, counting every channel.
    fn slot(self: *const Recorder, elapsed_ns: u64) u64 {
        const per_s = @as(u128, self.format.rate) * self.format.channels;
        return @intCast(@min(@as(u128, elapsed_ns) * per_s / ns_per_s, std.math.maxInt(u64)));
    }

    /// Bytes of sample data the WAV will carry, whole frames only.
    pub fn dataLen(self: *const Recorder) Error!u32 {
        const frames = self.samples.items.len / self.format.channels;
        const bytes = @as(u64, frames) * self.format.blockAlign();
        if (bytes > std.math.maxInt(u32) - header_len) return error.TooLong;
        return @intCast(bytes);
    }

    /// The whole file: RIFF header, then every complete frame. A trailing
    /// partial frame (the run stopped between channels) is left out, because
    /// a WAV cannot hold half a frame.
    pub fn write(self: *const Recorder, writer: anytype) !void {
        const f = self.format;
        const data = try self.dataLen();
        try writer.writeAll("RIFF");
        try writer.writeInt(u32, header_len - 8 + data, .little);
        try writer.writeAll("WAVEfmt ");
        try writer.writeInt(u32, 16, .little);
        try writer.writeInt(u16, 1, .little);
        try writer.writeInt(u16, f.channels, .little);
        try writer.writeInt(u32, f.rate, .little);
        try writer.writeInt(u32, f.rate * f.blockAlign(), .little);
        try writer.writeInt(u16, f.blockAlign(), .little);
        try writer.writeInt(u16, f.bits, .little);
        try writer.writeAll("data");
        try writer.writeInt(u32, data, .little);
        const count = data / f.bytesPerSample();
        for (self.samples.items[0..count]) |sample| {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, sample, .little);
            try writer.writeAll(bytes[0..f.bytesPerSample()]);
        }
    }
};

const test_allocator = std.testing.allocator;

fn testEncode(recorder: *const Recorder) !std.Io.Writer.Allocating {
    var out: std.Io.Writer.Allocating = .init(test_allocator);
    errdefer out.deinit();
    try recorder.write(&out.writer);
    return out;
}

fn le32(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

fn le16(bytes: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, bytes[at..][0..2], .little);
}

test "formats a WAV cannot carry as signed PCM are refused" {
    const bad = [_]Format{
        .{ .rate = 48000, .bits = 8, .channels = 2 },
        .{ .rate = 48000, .bits = 12, .channels = 2 },
        .{ .rate = 0, .bits = 16, .channels = 2 },
        .{ .rate = 48000, .bits = 16, .channels = 0 },
    };
    for (bad) |format| {
        try std.testing.expectError(error.BadFormat, Recorder.init(format));
    }
}

test "the header names the format and the data length" {
    var r = try Recorder.init(.{ .rate = 48000, .bits = 24, .channels = 2 });
    defer r.deinit(test_allocator);
    for (0..5) |i| {
        try r.push(test_allocator, 0, @intCast(0x00ABCDE0 + i));
    }
    var out = try testEncode(&r);
    defer out.deinit();
    const b = out.written();
    try std.testing.expectEqualStrings("RIFF", b[0..4]);
    try std.testing.expectEqualStrings("WAVEfmt ", b[8..16]);
    try std.testing.expectEqual(@as(u16, 1), le16(b, 20));
    try std.testing.expectEqual(@as(u16, 2), le16(b, 22));
    try std.testing.expectEqual(@as(u32, 48000), le32(b, 24));
    try std.testing.expectEqual(@as(u32, 48000 * 6), le32(b, 28));
    try std.testing.expectEqual(@as(u16, 6), le16(b, 32));
    try std.testing.expectEqual(@as(u16, 24), le16(b, 34));
    try std.testing.expectEqualStrings("data", b[36..40]);
    // Five samples are two whole stereo frames; the fifth is half a frame.
    try std.testing.expectEqual(@as(u32, 12), le32(b, 40));
    try std.testing.expectEqual(@as(u32, 36 + 12), le32(b, 4));
    try std.testing.expectEqual(@as(usize, 44 + 12), b.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xE0, 0xCD, 0xAB }, b[44..47]);
}

test "a 1 kHz tone reads back as 1 kHz for a quarter second" {
    const rate = 8000;
    var r = try Recorder.init(.{ .rate = rate, .bits = 16, .channels = 1 });
    defer r.deinit(test_allocator);
    const count = rate / 4;
    for (0..count) |i| {
        const t = @as(f64, @floatFromInt(i)) / rate;
        const level: i16 = @intFromFloat(@round(12000 * @sin(2 * std.math.pi * 1000 * t - 0.3)));
        const ns = @as(u64, i) * std.time.ns_per_s / rate;
        try r.push(test_allocator, ns, @as(u16, @bitCast(level)));
    }
    var out = try testEncode(&r);
    defer out.deinit();
    const data = out.written()[44..];
    const samples = data.len / 2;
    try std.testing.expectEqual(@as(usize, count), samples);
    try std.testing.expectEqual(@as(u64, 0), r.silent);
    var rising: usize = 0;
    var before: i16 = @bitCast(le16(data, 0));
    for (1..samples) |i| {
        const now: i16 = @bitCast(le16(data, i * 2));
        if (before < 0 and now >= 0) rising += 1;
        before = now;
    }
    // 0.25 s of 1 kHz is 250 cycles. The tone starts just below zero, so
    // each cycle's rising edge falls inside the quarter second.
    try std.testing.expectEqual(@as(usize, 250), rising);
}

test "slots the stream skipped come out as silence" {
    var r = try Recorder.init(.{ .rate = 1000, .bits = 16, .channels = 1 });
    defer r.deinit(test_allocator);
    for (0..3) |i| {
        try r.push(test_allocator, i * std.time.ns_per_ms, 0x1111);
    }
    try r.push(test_allocator, 10 * std.time.ns_per_ms, 0x2222);
    try std.testing.expectEqual(@as(usize, 11), r.samples.items.len);
    try std.testing.expectEqual(@as(u64, 7), r.silent);
    for (r.samples.items[3..10]) |s| {
        try std.testing.expectEqual(@as(u32, 0), s);
    }
    try std.testing.expectEqual(@as(u32, 0x2222), r.samples.items[10]);
}

test "an underrun pads whole stereo frames, so left stays left" {
    var r = try Recorder.init(.{ .rate = 1000, .bits = 16, .channels = 2 });
    defer r.deinit(test_allocator);
    try r.push(test_allocator, 0, 0xAAAA);
    try r.push(test_allocator, 0, 0xBBBB);
    try r.push(test_allocator, 5 * std.time.ns_per_ms, 0xAAAA);
    try std.testing.expectEqual(@as(u64, 8), r.silent);
    try std.testing.expectEqual(@as(usize, 11), r.samples.items.len);
    try std.testing.expectEqual(@as(u32, 0xAAAA), r.samples.items[10]);
}

test "a burst early for its slots goes where the stream is, with no silence" {
    var r = try Recorder.init(.{ .rate = 48000, .bits = 32, .channels = 2 });
    defer r.deinit(test_allocator);
    for (0..4) |i| {
        try r.push(test_allocator, 1000, @intCast(i));
    }
    try std.testing.expectEqual(@as(usize, 4), r.samples.items.len);
    try std.testing.expectEqual(@as(u64, 0), r.silent);
}

test "formats whose block align or byte rate overflow WAV header fields are refused" {
    const overflow = [_]Format{
        .{ .rate = 48000, .bits = 32, .channels = 20000 },
        .{ .rate = 0x4000_0000, .bits = 32, .channels = 2 },
    };
    for (overflow) |format| {
        try std.testing.expectError(error.BadFormat, Recorder.init(format));
    }
    const r = try Recorder.init(.{ .rate = 0x3FFF_FFFF, .bits = 16, .channels = 2 });
    try std.testing.expectEqual(std.math.maxInt(u64), r.slot(std.math.maxInt(u64)));
}
