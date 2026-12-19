//! Shared-memory linear-memory ABI constants and ring-buffer layouts for the
//! wasm32-freestanding RA8 emulator backend (RA8EMU-1446).
//!
//! All headers use `extern struct` with explicit 32-bit little-endian fields so
//! JavaScript / TypeScript WebWorkers and AudioWorklets can inspect linear
//! memory via `DataView` / `Uint32Array` / `Uint8ClampedArray` / `Int16Array`.
const std = @import("std");

pub const abi_version: u32 = 1;

/// Fixed linear-memory staging buffer sizes for framed `ra8_rpc` messages.
pub const rpc_req_capacity: u32 = 131_072; // 128 KiB (handles 64 KiB load_chunk + envelope)
pub const rpc_res_capacity: u32 = 262_144; // 256 KiB (response + queued events)

/// Framebuffer header constants (RGBA8888 little-endian bytes: [R, G, B, A]).
pub const fb_magic: u32 = 0x5241_3846; // 'RA8F'
pub const fb_format_rgba8888: u32 = 1;

/// Audio PCM ring constants (signed 16-bit interleaved LE PCM).
pub const audio_magic: u32 = 0x5241_3841; // 'RA8A'
pub const audio_format_pcm_s16le: u32 = 1;
pub const audio_default_rate_hz: u32 = 48_000;
pub const audio_default_channels: u32 = 2;
pub const audio_ring_capacity_samples: u32 = 16_384; // 8,192 stereo frames (~170 ms @ 48 kHz)
pub const audio_ring_mask: u32 = audio_ring_capacity_samples - 1;

/// Negative status codes returned by exported WASM entrypoints.
pub const status = struct {
    pub const ok: i32 = 0;
    pub const tick_budget: i32 = 1;
    pub const err_bad_len: i32 = -1;
    pub const err_not_initialized: i32 = -2;
    pub const err_no_space: i32 = -3;
    pub const err_protocol: i32 = -4;
    pub const err_no_session: i32 = -5;
    pub const err_runtime: i32 = -6;
};

/// 32-byte shared-memory framebuffer metadata header (`ra8_wasm_fb_header_ptr`).
pub const FbHeader = extern struct {
    magic: u32 = fb_magic,
    width: u32 = 0,
    height: u32 = 0,
    stride_bytes: u32 = 0,
    format: u32 = fb_format_rgba8888,
    generation: u32 = 0,
    /// Packed dirty origin: `(x: u16) | ((y: u16) << 16)`.
    dirty_x_y: u32 = 0,
    /// Packed dirty extent: `(w: u16) | ((h: u16) << 16)`.
    dirty_w_h: u32 = 0,

    pub fn setDirty(self: *FbHeader, x: u16, y: u16, w: u16, h: u16) void {
        self.dirty_x_y = packU16Pair(x, y);
        self.dirty_w_h = packU16Pair(w, h);
    }
};

/// 32-byte lock-free SPSC PCM audio ring header (`ra8_wasm_audio_header_ptr`).
///
/// Producer (WASM SSIE tap) advances `write_idx` monotonically (wrapping u32);
/// consumer (JS AudioWorklet) reads `samples[idx & (capacity_samples - 1)]`
/// and advances `read_idx` via `ra8_wasm_audio_consume`.
pub const AudioRingHeader = extern struct {
    magic: u32 = audio_magic,
    sample_rate: u32 = audio_default_rate_hz,
    channels: u32 = audio_default_channels,
    capacity_samples: u32 = audio_ring_capacity_samples,
    write_idx: u32 = 0,
    read_idx: u32 = 0,
    dropped_samples: u32 = 0,
    format: u32 = audio_format_pcm_s16le,

    pub fn available(self: *const AudioRingHeader) u32 {
        return @min(self.write_idx -% self.read_idx, self.capacity_samples);
    }

    pub fn reset(self: *AudioRingHeader) void {
        self.sample_rate = audio_default_rate_hz;
        self.channels = audio_default_channels;
        self.capacity_samples = audio_ring_capacity_samples;
        self.write_idx = 0;
        self.read_idx = 0;
        self.dropped_samples = 0;
        self.format = audio_format_pcm_s16le;
    }
};

/// Fixed-size SPSC PCM audio ring buffer with its 32-byte ABI header.
pub const AudioRing = struct {
    header: AudioRingHeader = .{},
    samples: [audio_ring_capacity_samples]i16 = @splat(0),

    pub fn reset(self: *AudioRing) void {
        self.header.reset();
        @memset(&self.samples, 0);
    }

    pub fn push(self: *AudioRing, sample: i16) void {
        const used = self.header.write_idx -% self.header.read_idx;
        if (used >= audio_ring_capacity_samples) {
            self.header.read_idx +%= 1;
            self.header.dropped_samples +%= 1;
        }
        self.samples[self.header.write_idx & audio_ring_mask] = sample;
        self.header.write_idx +%= 1;
    }

    pub fn available(self: *const AudioRing) u32 {
        return self.header.available();
    }

    pub fn consume(self: *AudioRing, count: u32) u32 {
        const take = @min(count, self.available());
        self.header.read_idx +%= take;
        return take;
    }

    pub fn readInto(self: *AudioRing, out: []i16) usize {
        const take: usize = @min(out.len, self.available());
        for (0..take) |i| {
            const idx = self.header.read_idx +% @as(u32, @intCast(i));
            out[i] = self.samples[idx & audio_ring_mask];
        }
        self.header.read_idx +%= @intCast(take);
        return take;
    }
};

pub fn packU16Pair(lo: u16, hi: u16) u32 {
    return @as(u32, lo) | (@as(u32, hi) << 16);
}

pub fn unpackLo(packed_val: u32) u16 {
    return @truncate(packed_val);
}

pub fn unpackHi(packed_val: u32) u16 {
    return @truncate(packed_val >> 16);
}

comptime {
    std.debug.assert(@sizeOf(FbHeader) == 32);
    std.debug.assert(@sizeOf(AudioRingHeader) == 32);
    std.debug.assert(@offsetOf(FbHeader, "generation") == 20);
    std.debug.assert(@offsetOf(AudioRingHeader, "write_idx") == 16);
    std.debug.assert(@offsetOf(AudioRingHeader, "read_idx") == 20);
    std.debug.assert((audio_ring_capacity_samples & audio_ring_mask) == 0);
}

// --- tests ---

test "FbHeader and AudioRingHeader pack fields at pinned ABI offsets" {
    var fb: FbHeader = .{};
    fb.setDirty(12, 34, 480, 320);
    try std.testing.expectEqual(fb_magic, fb.magic);
    try std.testing.expectEqual(@as(u16, 12), unpackLo(fb.dirty_x_y));
    try std.testing.expectEqual(@as(u16, 34), unpackHi(fb.dirty_x_y));
    try std.testing.expectEqual(@as(u16, 480), unpackLo(fb.dirty_w_h));
    try std.testing.expectEqual(@as(u16, 320), unpackHi(fb.dirty_w_h));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(FbHeader));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(AudioRingHeader));
}

test "AudioRing pushes, wraps, drops oldest on overflow, and consumes accurately" {
    var ring: AudioRing = .{};
    ring.push(100);
    ring.push(-200);
    ring.push(32767);
    try std.testing.expectEqual(@as(u32, 3), ring.available());
    var out: [4]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 3), ring.readInto(&out));
    try std.testing.expectEqualSlices(i16, &.{ 100, -200, 32767 }, out[0..3]);
    try std.testing.expectEqual(@as(u32, 0), ring.available());

    var i: u32 = 0;
    while (i < audio_ring_capacity_samples + 5) : (i += 1) {
        ring.push(@intCast(i & 0x7FFF));
    }
    try std.testing.expectEqual(audio_ring_capacity_samples, ring.available());
    try std.testing.expectEqual(@as(u32, 5), ring.header.dropped_samples);
    try std.testing.expectEqual(@as(u32, 10), ring.consume(10));
    try std.testing.expectEqual(audio_ring_capacity_samples - 10, ring.available());
}
