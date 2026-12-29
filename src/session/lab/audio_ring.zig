//! Pure in-memory audio PCM ring buffer & WAV encoder (RA8EMU-1460, ADR 0004 D20).
//!
//! Collects signed 16-bit interleaved PCM samples from emulated I2S/SSIE or
//! 12-bit DAC peripherals with monotonic sequence indexing. Serves both:
//! - CLI WAV dump (`writeWav`), and
//! - Remote RPC live audio streaming via `lab_audio_poll` (`0x01AE`).
const std = @import("std");

const ssie_tap = @import("ra8_chip").periph.ssie.tap;

const default_sample_rate: u32 = 48_000;
const default_channels: u8 = 2;
pub const ring_capacity: usize = 16_384; // power of two; ~170 ms stereo @ 48 kHz
const ring_mask: usize = ring_capacity - 1;
const wav_header_len: u32 = 44;

pub const PollResult = struct {
    sample_rate: u32,
    channels: u8,
    next_seq: u64,
    dropped_samples: u64,
    samples_written: usize,
};

pub const AudioRing = struct {
    sample_rate: u32 = default_sample_rate,
    channels: u8 = default_channels,
    samples: [ring_capacity]i16 = @splat(0),
    total_written: u64 = 0,
    overruns: u64 = 0,

    pub fn init(sample_rate: u32, channels: u8) AudioRing {
        return .{
            .sample_rate = if (sample_rate == 0) default_sample_rate else sample_rate,
            .channels = if (channels == 0) default_channels else channels,
        };
    }

    pub fn reset(self: *AudioRing) void {
        self.total_written = 0;
        self.overruns = 0;
    }

    /// Push one signed 16-bit PCM sample into the ring.
    pub fn pushSample(self: *AudioRing, sample: i16) void {
        const idx: usize = @intCast(self.total_written & ring_mask);
        if (self.total_written >= ring_capacity) {
            self.overruns += 1;
        }
        self.samples[idx] = sample;
        self.total_written += 1;
    }

    /// Push a slice of interleaved signed 16-bit PCM samples.
    pub fn pushSamples(self: *AudioRing, pcm: []const i16) void {
        for (pcm) |s| {
            self.pushSample(s);
        }
    }

    /// Convert an SSIE shift word (`data_bits` in 8..32) to signed `i16` and push it.
    pub fn pushSsieWord(self: *AudioRing, data_bits: u6, right_justified: bool, word: u32) void {
        const shape: ssie_tap.Shape = .{ .data_bits = data_bits, .channels = 2, .right_justified = right_justified };
        self.pushSample(shape.toI16(word));
    }

    /// Convert a 12-bit unsigned DAC code (`0..4095`) to centered signed `i16` and push it.
    pub fn pushDacCode(self: *AudioRing, code_12bit: u16) void {
        const clamped: i32 = @intCast(code_12bit & 0x0FFF);
        const centered: i32 = (clamped - 2048) << 4;
        self.pushSample(@intCast(std.math.clamp(centered, -32768, 32767)));
    }

    /// Direct `ssie.tap.Tap` listener using default 16-bit right-justified PCM conversion.
    pub fn ssieTap(self: *AudioRing) ssie_tap.Tap {
        return .{ .context = self, .sample = directSsieSample };
    }

    fn directSsieSample(ctx: *anyopaque, word: u32) void {
        const self: *AudioRing = @ptrCast(@alignCast(ctx));
        self.pushSsieWord(16, true, word);
    }

    /// Stateless consumer poll: reads up to `out_pcm.len` samples starting at `since_seq`.
    pub fn pollSince(self: *const AudioRing, since_seq: u64, out_pcm: []i16) PollResult {
        const head = self.total_written;
        const oldest = head -| @as(u64, ring_capacity);
        var cursor = since_seq;
        var dropped: u64 = 0;
        if (cursor < oldest) {
            dropped = oldest - cursor;
            cursor = oldest;
        }
        if (cursor >= head) {
            return .{
                .sample_rate = self.sample_rate,
                .channels = self.channels,
                .next_seq = head,
                .dropped_samples = dropped,
                .samples_written = 0,
            };
        }
        const avail: usize = @intCast(@min(head - cursor, @as(u64, out_pcm.len)));
        var i: usize = 0;
        while (i < avail) : (i += 1) {
            const idx: usize = @intCast((cursor + i) & ring_mask);
            out_pcm[i] = self.samples[idx];
        }
        return .{
            .sample_rate = self.sample_rate,
            .channels = self.channels,
            .next_seq = cursor + avail,
            .dropped_samples = dropped,
            .samples_written = avail,
        };
    }

    /// Encode all currently retained complete frames in the ring as a 16-bit PCM WAV.
    pub fn writeWav(self: *const AudioRing, out: *std.Io.Writer) !usize {
        const oldest = self.total_written -| @as(u64, ring_capacity);
        const total_avail: usize = @intCast(self.total_written - oldest);
        const ch: usize = @max(@as(usize, self.channels), 1);
        const aligned_samples = (total_avail / ch) * ch;
        const data_bytes: u32 = @intCast(aligned_samples * 2);

        try writeWavHeader(out, self.sample_rate, @intCast(ch), data_bytes);
        var i: usize = 0;
        while (i < aligned_samples) : (i += 1) {
            const idx: usize = @intCast((oldest + i) & ring_mask);
            try out.writeInt(i16, self.samples[idx], .little);
        }
        return aligned_samples;
    }
};

/// Dynamic `ssie.tap.Tap` adapter that tracks live `SSICR` word width/justification
/// and forwards to any previously installed SSIE listener.
pub const SsieTapAdapter = struct {
    ring: *AudioRing,
    ssicr: ?*const u32 = null,
    default_bits: u6 = 16,
    default_right_justified: bool = true,
    next: ?ssie_tap.Tap = null,

    pub fn tap(self: *SsieTapAdapter) ssie_tap.Tap {
        return .{ .context = self, .sample = onSample };
    }

    fn onSample(ctx: *anyopaque, word: u32) void {
        const self: *SsieTapAdapter = @ptrCast(@alignCast(ctx));
        if (self.ssicr) |reg| {
            if (ssie_tap.shape(reg.*)) |sh| {
                self.ring.channels = @intCast(sh.channels);
                self.ring.pushSsieWord(sh.data_bits, sh.right_justified, word);
            } else {
                self.ring.pushSsieWord(self.default_bits, self.default_right_justified, word);
            }
        } else {
            self.ring.pushSsieWord(self.default_bits, self.default_right_justified, word);
        }
        if (self.next) |chained| chained.call(word);
    }
};

/// Write a standard 44-byte RIFF/WAVE header for signed 16-bit little-endian PCM.
fn writeWavHeader(out: *std.Io.Writer, sample_rate: u32, channels: u16, data_bytes: u32) !void {
    const block_align = std.math.mul(u16, channels, 2) catch return error.InvalidWavFormat;
    const byte_rate = std.math.mul(u32, sample_rate, block_align) catch return error.InvalidWavFormat;
    const riff_size = std.math.add(u32, wav_header_len - 8, data_bytes) catch return error.InvalidWavFormat;
    try out.writeAll("RIFF");
    try out.writeInt(u32, riff_size, .little);
    try out.writeAll("WAVEfmt ");
    try out.writeInt(u32, 16, .little);
    try out.writeInt(u16, 1, .little);
    try out.writeInt(u16, channels, .little);
    try out.writeInt(u32, sample_rate, .little);
    try out.writeInt(u32, byte_rate, .little);
    try out.writeInt(u16, block_align, .little);
    try out.writeInt(u16, 16, .little);
    try out.writeAll("data");
    try out.writeInt(u32, data_bytes, .little);
}

test "audio ring converts SSIE and DAC samples, polls incrementally, and writes WAV" {
    var ring = AudioRing.init(48_000, 2);
    ring.pushSsieWord(16, true, 0x1234);
    ring.pushSsieWord(24, true, 0x007F_FF00);
    ring.pushDacCode(4095);
    ring.pushDacCode(0);

    var buf: [8]i16 = undefined;
    const p1 = ring.pollSince(0, buf[0..2]);
    try std.testing.expectEqual(@as(usize, 2), p1.samples_written);
    try std.testing.expectEqual(@as(u64, 2), p1.next_seq);
    try std.testing.expectEqual(@as(i16, 0x1234), buf[0]);
    try std.testing.expectEqual(@as(i16, 0x7FFF), buf[1]);

    const p2 = ring.pollSince(p1.next_seq, buf[0..4]);
    try std.testing.expectEqual(@as(usize, 2), p2.samples_written);
    try std.testing.expectEqual(@as(u64, 4), p2.next_seq);
    try std.testing.expect(buf[0] > 30_000);
    try std.testing.expectEqual(@as(i16, -32768), buf[1]);

    var wav_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer wav_out.deinit();
    const written = try ring.writeWav(&wav_out.writer);
    try std.testing.expectEqual(@as(usize, 4), written);
    const bytes = wav_out.written();
    try std.testing.expectEqualStrings("RIFF", bytes[0..4]);
    try std.testing.expectEqualStrings("WAVE", bytes[8..12]);
    try std.testing.expectEqual(@as(usize, 44 + 8), bytes.len);
}

test "audio ring reports dropped_samples when consumer falls behind ring capacity" {
    var ring = AudioRing.init(44_100, 1);
    var i: usize = 0;
    while (i < ring_capacity + 100) : (i += 1) {
        ring.pushSample(@intCast(@as(isize, @intCast(i % 1000)) - 500));
    }
    var out: [16]i16 = undefined;
    const res = ring.pollSince(0, &out);
    try std.testing.expectEqual(@as(u64, 100), res.dropped_samples);
    try std.testing.expectEqual(@as(usize, 16), res.samples_written);
    try std.testing.expectEqual(@as(u64, 116), res.next_seq);
}

test "SSIE widths outside 1..32 bits convert to silence and an overflowing WAV header is refused" {
    try std.testing.expectEqual(@as(i16, 0), (ssie_tap.Shape{ .data_bits = 0, .channels = 2, .right_justified = true }).toI16(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(i16, 0), (ssie_tap.Shape{ .data_bits = 47, .channels = 2, .right_justified = false }).toI16(0xFFFF_FFFF));
    try std.testing.expectEqual(@as(i16, 0), (ssie_tap.Shape{ .data_bits = 63, .channels = 2, .right_justified = true }).toI16(0xFFFF_FFFF));
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.InvalidWavFormat, writeWavHeader(&w, 48_000, 0x8000, 0));
    try std.testing.expectError(error.InvalidWavFormat, writeWavHeader(&w, std.math.maxInt(u32), 2, 0));
}

test "writeWavHeader rejects RIFF size u32 overflow" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expectError(error.InvalidWavFormat, writeWavHeader(&w, 48_000, 2, std.math.maxInt(u32)));
}

test "AudioRing ssieTap and SsieTapAdapter decode live SSICR shape and chain listeners" {
    var ring = AudioRing.init(48_000, 2);
    ring.ssieTap().call(0x0000_1234);

    var ssicr: u32 = (5 << ssie_tap.dwl_shift) | ssie_tap.pdta; // 24-bit right-justified, 2ch
    var forwarded: u32 = 0;
    const Next = struct {
        fn hear(ctx: *anyopaque, word: u32) void {
            const dst: *u32 = @ptrCast(@alignCast(ctx));
            dst.* = word;
        }
    };
    var adapter: SsieTapAdapter = .{
        .ring = &ring,
        .ssicr = &ssicr,
        .next = .{ .context = &forwarded, .sample = Next.hear },
    };
    adapter.tap().call(0x007F_FF00);
    try std.testing.expectEqual(@as(u32, 0x007F_FF00), forwarded);

    var out: [4]i16 = undefined;
    const res = ring.pollSince(0, &out);
    try std.testing.expectEqual(@as(usize, 2), res.samples_written);
    try std.testing.expectEqual(@as(i16, 0x1234), out[0]);
    try std.testing.expectEqual(@as(i16, 0x7FFF), out[1]);
}
