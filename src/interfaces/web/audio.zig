//! Non-destructive SSIE stereo `i16` PCM ring tap for `ra8.web` (RA8EMU-1607).
const std = @import("std");

const ssie = @import("ra8_chip").periph.ssie;

pub const audio_ring_frames: usize = 32_768;

pub const AudioChunk = struct {
    samples_copied: usize = 0,
    sample_rate_hz: u32 = 48_000,
    seq: u64 = 0,
    dropped_frames: u64 = 0,
};

pub const AudioTapRing = struct {
    ring: [audio_ring_frames * 2]i16 = @splat(0),
    total_frames: u64 = 0,
    pending_left: i16 = 0,
    word_phase: u1 = 0,
    prev_tap: ?ssie.tap.Tap = null,
    ssie_ch: ?*const ssie.Channel = null,
    fallback_bits: u8 = 16,

    pub fn resetStream(self: *AudioTapRing) void {
        self.pending_left = 0;
        self.word_phase = 0;
        self.prev_tap = null;
        self.ssie_ch = null;
    }

    pub fn attachChannel(self: *AudioTapRing, ch: *ssie.Channel) void {
        self.prev_tap = ch.listener;
        self.ssie_ch = ch;
        ch.listener = .{ .context = self, .sample = tapThunk };
    }

    pub fn tapThunk(ctx: *anyopaque, word: u32) void {
        const self: *AudioTapRing = @ptrCast(@alignCast(ctx));
        if (self.prev_tap) |prev| prev.sample(prev.context, word);
        const s16 = self.decodeSampleI16(word);
        if (self.word_phase == 0) {
            self.pending_left = s16;
            self.word_phase = 1;
        } else {
            self.word_phase = 0;
            self.pushStereoFrame(self.pending_left, s16);
        }
    }

    pub fn decodeSampleI16(self: *const AudioTapRing, word: u32) i16 {
        if (self.ssie_ch) |ch| {
            if (ssie.tap.shape(ch.ssicr)) |sh| return sh.toI16(word);
        }
        const raw: i32 = @bitCast(word);
        if (self.fallback_bits == 16) {
            const upper = word & 0xFFFF_0000;
            if (upper == 0x0000_0000 or upper == 0xFFFF_0000) return @truncate(raw);
        } else if (self.fallback_bits == 24) {
            const upper = word & 0xFF00_0000;
            if (upper == 0x0000_0000 or upper == 0xFF00_0000) {
                const s24: i24 = @truncate(raw);
                return @truncate(s24 >> 8);
            }
        }
        return @truncate(raw >> 16);
    }

    pub fn pushStereoFrame(self: *AudioTapRing, left: i16, right: i16) void {
        const slot: usize = @intCast(self.total_frames % audio_ring_frames);
        self.ring[slot * 2] = left;
        self.ring[slot * 2 + 1] = right;
        self.total_frames +%= 1;
    }

    pub fn readSince(self: *const AudioTapRing, since_seq: u64, out_pcm: []i16, sample_rate_hz: u32) AudioChunk {
        const head = self.total_frames;
        if (since_seq >= head or out_pcm.len < 2) {
            return .{
                .samples_copied = 0,
                .sample_rate_hz = sample_rate_hz,
                .seq = head,
                .dropped_frames = 0,
            };
        }
        const oldest = head -| audio_ring_frames;
        const dropped: u64 = if (since_seq < oldest) oldest - since_seq else 0;
        const start = @max(since_seq, oldest);
        const avail_frames = head - start;
        const max_out_frames: u64 = @intCast(out_pcm.len / 2);
        const copy_frames: usize = @intCast(@min(avail_frames, max_out_frames));

        for (0..copy_frames) |i| {
            const slot: usize = @intCast((start + i) % audio_ring_frames);
            out_pcm[i * 2] = self.ring[slot * 2];
            out_pcm[i * 2 + 1] = self.ring[slot * 2 + 1];
        }
        return .{
            .samples_copied = copy_frames * 2,
            .sample_rate_hz = sample_rate_hz,
            .seq = start + copy_frames,
            .dropped_frames = dropped,
        };
    }
};

test "AudioTapRing tees stereo PCM frames and advances sequence cursors" {
    var ring: AudioTapRing = .{};
    AudioTapRing.tapThunk(&ring, 0x0000_1234);
    AudioTapRing.tapThunk(&ring, 0xFFFF_FFFE);
    AudioTapRing.tapThunk(&ring, 0x0000_0100);
    AudioTapRing.tapThunk(&ring, 0x0000_0200);

    var out: [8]i16 = @splat(0);
    const chunk = ring.readSince(0, &out, 48_000);
    try std.testing.expectEqual(@as(usize, 4), chunk.samples_copied);
    try std.testing.expectEqual(@as(u64, 2), chunk.seq);
    try std.testing.expectEqual(@as(i16, 0x1234), out[0]);
    try std.testing.expectEqual(@as(i16, -2), out[1]);
    try std.testing.expectEqual(@as(i16, 0x0100), out[2]);
    try std.testing.expectEqual(@as(i16, 0x0200), out[3]);

    const empty = ring.readSince(chunk.seq, &out, 48_000);
    try std.testing.expectEqual(@as(usize, 0), empty.samples_copied);
}
