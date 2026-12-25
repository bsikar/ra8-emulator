//! Programmable deterministic link-impairment fault injector (RA8EMU-1458, ADR 0004 D20).
//!
//! Models propagation latency, bounded jitter, packet drop (probabilistic ppm
//! or deterministic every-N), and bit-flip corruption (probabilistic ppm or
//! exact bit offset) with reproducible seeded PRNG delivery scheduling.
const std = @import("std");

const max_payload_bytes: usize = 2048;

pub const Profile = struct {
    base_latency_ns: u64 = 0,
    jitter_ns: u64 = 0,
    drop_ppm: u32 = 0,
    drop_every_n: u32 = 0,
    bit_flip_ppm: u32 = 0,
    flip_bit_offset: ?usize = null,
    seed: u64 = 0x5EED_1458,

    pub fn isPassThrough(self: Profile) bool {
        return self.base_latency_ns == 0 and self.jitter_ns == 0 and
            self.drop_ppm == 0 and self.drop_every_n == 0 and
            self.bit_flip_ppm == 0 and self.flip_bit_offset == null;
    }
};

pub const Stats = struct {
    submitted: u64 = 0,
    delivered: u64 = 0,
    dropped: u64 = 0,
    corrupted_packets: u64 = 0,
    flipped_bits: u64 = 0,
};

pub const QueuedPacket = struct {
    deliver_at_ns: u64,
    seq: u64,
    src_id: u16,
    dst_id: u16,
    meta: u32,
    len: u16,
    data: [max_payload_bytes]u8,

    pub fn payload(self: *const QueuedPacket) []const u8 {
        return self.data[0..self.len];
    }
};

const SubmitOutcome = enum { queued, dropped };

pub const Queue = struct {
    profile: Profile = .{},
    prng: std.Random.DefaultPrng,
    items: std.ArrayListUnmanaged(QueuedPacket) = .empty,
    next_seq: u64 = 1,
    stats: Stats = .{},

    pub fn init(profile: Profile) Queue {
        return .{
            .profile = profile,
            .prng = std.Random.DefaultPrng.init(profile.seed),
        };
    }

    pub fn deinit(self: *Queue, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
    }

    pub fn setProfile(self: *Queue, profile: Profile) void {
        self.profile = profile;
        self.prng = std.Random.DefaultPrng.init(profile.seed);
    }

    /// Submit a packet at `now_ns`; applies drop, bit flips, and latency/jitter.
    pub fn submit(
        self: *Queue,
        allocator: std.mem.Allocator,
        now_ns: u64,
        src_id: u16,
        dst_id: u16,
        meta: u32,
        bytes: []const u8,
    ) !SubmitOutcome {
        if (bytes.len > max_payload_bytes) return error.PacketTooLarge;
        self.stats.submitted += 1;
        if (self.shouldDrop()) {
            self.stats.dropped += 1;
            return .dropped;
        }
        var pkt: QueuedPacket = .{
            .deliver_at_ns = now_ns +| self.sampleDelayNs(),
            .seq = self.next_seq,
            .src_id = src_id,
            .dst_id = dst_id,
            .meta = meta,
            .len = @intCast(bytes.len),
            .data = undefined,
        };
        self.next_seq += 1;
        @memcpy(pkt.data[0..bytes.len], bytes);
        self.applyBitFlips(pkt.data[0..bytes.len]);
        try self.insertSorted(allocator, pkt);
        return .queued;
    }

    /// Drain all packets whose `deliver_at_ns <= now_ns` into `handler`.
    pub fn drainDue(
        self: *Queue,
        now_ns: u64,
        ctx: anytype,
        comptime handler: fn (@TypeOf(ctx), *const QueuedPacket) anyerror!void,
    ) !usize {
        var count: usize = 0;
        while (self.items.items.len > 0 and self.items.items[0].deliver_at_ns <= now_ns) {
            const pkt = self.items.orderedRemove(0);
            try handler(ctx, &pkt);
            self.stats.delivered += 1;
            count += 1;
        }
        return count;
    }

    fn shouldDrop(self: *Queue) bool {
        if (self.profile.drop_every_n > 0 and (self.stats.submitted % self.profile.drop_every_n) == 0) {
            return true;
        }
        if (self.profile.drop_ppm == 0) return false;
        if (self.profile.drop_ppm >= 1_000_000) return true;
        return self.prng.random().uintLessThan(u32, 1_000_000) < self.profile.drop_ppm;
    }

    fn sampleDelayNs(self: *Queue) u64 {
        const base = self.profile.base_latency_ns;
        const jit: u64 = @min(self.profile.jitter_ns, (std.math.maxInt(u64) - 1) / 2);
        if (jit == 0) return base;
        const span = jit * 2 + 1;
        const delta = self.prng.random().uintLessThan(u64, span);
        if (delta >= jit) return base +| (delta - jit);
        return base -| (jit - delta);
    }

    fn applyBitFlips(self: *Queue, buf: []u8) void {
        var flips: u64 = 0;
        if (self.profile.flip_bit_offset) |bit_off| {
            if (bit_off < buf.len * 8) {
                buf[bit_off / 8] ^= (@as(u8, 1) << @intCast(bit_off % 8));
                flips += 1;
            }
        }
        if (self.profile.bit_flip_ppm > 0) {
            flips += self.flipRandomBits(buf);
        }
        if (flips > 0) {
            self.stats.corrupted_packets += 1;
            self.stats.flipped_bits += flips;
        }
    }

    fn flipRandomBits(self: *Queue, buf: []u8) u64 {
        const rand = self.prng.random();
        var flips: u64 = 0;
        for (buf) |*byte| {
            var bit: u3 = 0;
            while (true) {
                if (rand.uintLessThan(u32, 1_000_000) < self.profile.bit_flip_ppm) {
                    byte.* ^= (@as(u8, 1) << bit);
                    flips += 1;
                }
                if (bit == 7) break;
                bit += 1;
            }
        }
        return flips;
    }

    fn insertSorted(self: *Queue, allocator: std.mem.Allocator, pkt: QueuedPacket) !void {
        var idx: usize = self.items.items.len;
        while (idx > 0) {
            const prev = self.items.items[idx - 1];
            if (prev.deliver_at_ns < pkt.deliver_at_ns) break;
            if (prev.deliver_at_ns == pkt.deliver_at_ns and prev.seq < pkt.seq) break;
            idx -= 1;
        }
        try self.items.insert(allocator, idx, pkt);
    }
};

/// Parse a comma-separated CLI impairment spec, e.g.
/// `latency_us=500,jitter_us=100,drop_ppm=10000,flip_ppm=50,seed=42`.
pub fn parseSpec(spec: []const u8) error{InvalidImpairmentSpec}!Profile {
    var profile: Profile = .{};
    if (spec.len == 0) return profile;
    var it = std.mem.splitScalar(u8, spec, ',');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, part, '=') orelse return error.InvalidImpairmentSpec;
        try applyKeyValue(&profile, part[0..eq], part[eq + 1 ..]);
    }
    return profile;
}

const SpecKey = enum { latency_ns, latency_us, jitter_us, drop_ppm, drop_every, flip_ppm, seed };

const spec_keys = std.StaticStringMap(SpecKey).initComptime(.{
    .{ "latency_ns", .latency_ns },
    .{ "latency_us", .latency_us },
    .{ "jitter_us", .jitter_us },
    .{ "drop_ppm", .drop_ppm },
    .{ "drop_every", .drop_every },
    .{ "flip_ppm", .flip_ppm },
    .{ "seed", .seed },
});

fn parseSpecU64(val: []const u8) error{InvalidImpairmentSpec}!u64 {
    return std.fmt.parseInt(u64, val, 10) catch return error.InvalidImpairmentSpec;
}

fn parseSpecU32(val: []const u8) error{InvalidImpairmentSpec}!u32 {
    return std.fmt.parseInt(u32, val, 10) catch return error.InvalidImpairmentSpec;
}

fn parseSpecUsToNs(val: []const u8) error{InvalidImpairmentSpec}!u64 {
    const us = try parseSpecU64(val);
    return std.math.mul(u64, us, std.time.ns_per_us) catch return error.InvalidImpairmentSpec;
}

fn applyKeyValue(profile: *Profile, key: []const u8, val: []const u8) error{InvalidImpairmentSpec}!void {
    const tag = spec_keys.get(key) orelse return error.InvalidImpairmentSpec;
    switch (tag) {
        .latency_ns => profile.base_latency_ns = try parseSpecU64(val),
        .latency_us => profile.base_latency_ns = try parseSpecUsToNs(val),
        .jitter_us => profile.jitter_ns = try parseSpecUsToNs(val),
        .drop_ppm => profile.drop_ppm = try parseSpecU32(val),
        .drop_every => profile.drop_every_n = try parseSpecU32(val),
        .flip_ppm => profile.bit_flip_ppm = try parseSpecU32(val),
        .seed => profile.seed = try parseSpecU64(val),
    }
}

test "impairment queue applies deterministic latency, drop_every_n, and exact bit flip" {
    const alloc = std.testing.allocator;
    var q = Queue.init(.{
        .base_latency_ns = 5_000,
        .drop_every_n = 2,
        .flip_bit_offset = 0,
    });
    defer q.deinit(alloc);

    try std.testing.expectEqual(SubmitOutcome.queued, try q.submit(alloc, 100, 0, 1, 0, &.{ 0xAA, 0x55 }));
    try std.testing.expectEqual(SubmitOutcome.dropped, try q.submit(alloc, 200, 0, 1, 0, &.{ 0xBB, 0x66 }));
    try std.testing.expectEqual(SubmitOutcome.queued, try q.submit(alloc, 300, 0, 1, 0, &.{ 0x00, 0x11 }));

    var col: Collector = .{};
    try std.testing.expectEqual(@as(usize, 0), try q.drainDue(5_099, &col, Collector.onPacket));
    try std.testing.expectEqual(@as(usize, 1), try q.drainDue(5_100, &col, Collector.onPacket));
    try std.testing.expectEqual(@as(u8, 0xAB), col.last_first_byte);
    try std.testing.expectEqual(@as(usize, 1), try q.drainDue(6_000, &col, Collector.onPacket));
    try std.testing.expectEqual(@as(u8, 0x01), col.last_first_byte);
    try std.testing.expectEqual(@as(u64, 1), q.stats.dropped);
    try std.testing.expectEqual(@as(u64, 2), q.stats.corrupted_packets);
    try std.testing.expectEqual(@as(u64, 2), q.stats.flipped_bits);
}

test "parseSpec parses CLI impairment syntax cleanly" {
    const p = try parseSpec("latency_us=250,jitter_us=50,drop_ppm=10000,flip_ppm=25,seed=99");
    try std.testing.expectEqual(@as(u64, 250_000), p.base_latency_ns);
    try std.testing.expectEqual(@as(u64, 50_000), p.jitter_ns);
    try std.testing.expectEqual(@as(u32, 10_000), p.drop_ppm);
    try std.testing.expectEqual(@as(u32, 25), p.bit_flip_ppm);
    try std.testing.expectEqual(@as(u64, 99), p.seed);
    try std.testing.expectError(error.InvalidImpairmentSpec, parseSpec("unknown=1"));
}

const Collector = struct {
    seen: usize = 0,
    last_ts: u64 = 0,
    last_first_byte: u8 = 0,

    fn onPacket(self: *Collector, pkt: *const QueuedPacket) !void {
        self.seen += 1;
        self.last_ts = pkt.deliver_at_ns;
        self.last_first_byte = if (pkt.len > 0) pkt.data[0] else 0;
    }
};

test "parseSpec rejects u64 overflow and submit saturates extreme latency/jitter" {
    try std.testing.expectError(error.InvalidImpairmentSpec, parseSpec("latency_us=18446744073709551615"));
    try std.testing.expectError(error.InvalidImpairmentSpec, parseSpec("jitter_us=18446744073709551615"));
    var q = Queue.init(.{ .base_latency_ns = std.math.maxInt(u64) - 10, .jitter_ns = std.math.maxInt(u64) });
    defer q.deinit(std.testing.allocator);
    const out = try q.submit(std.testing.allocator, std.math.maxInt(u64) - 5, 0, 1, 0, "ok");
    try std.testing.expectEqual(SubmitOutcome.queued, out);
}
