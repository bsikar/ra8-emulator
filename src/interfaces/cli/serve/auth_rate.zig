//! Per-source-IP exponential authentication failure backoff (`serve/mux.zig`, RA8EMU-1503).
//! Tracks failed auth attempts over a 60-second window; reaching 10 failures triggers a
//! 60-second ban that doubles on repeated offenses (60s -> 120s -> 240s -> 480s -> 960s).
const std = @import("std");

pub const window_ns: i96 = 60 * std.time.ns_per_s;
pub const max_failures: u32 = 10;
pub const base_ban_ns: i96 = 60 * std.time.ns_per_s;
pub const max_ban_shift: u4 = 4;
pub const max_entries: usize = 64;

pub const IpKey = struct {
    is_v6: bool = false,
    bytes: [16]u8 = @splat(0),

    pub fn fromAddress(addr: std.Io.net.IpAddress) IpKey {
        return switch (addr) {
            .ip4 => |v4| blk: {
                var key: IpKey = .{ .is_v6 = false };
                @memcpy(key.bytes[0..4], &v4.bytes);
                break :blk key;
            },
            .ip6 => |v6| .{ .is_v6 = true, .bytes = v6.bytes },
        };
    }

    pub fn eql(self: IpKey, other: IpKey) bool {
        return self.is_v6 == other.is_v6 and std.mem.eql(u8, &self.bytes, &other.bytes);
    }
};

const Entry = struct {
    active: bool = false,
    key: IpKey = .{},
    window_start_ns: i96 = 0,
    last_seen_ns: i96 = 0,
    failures: u32 = 0,
    ban_until_ns: i96 = 0,
    ban_level: u8 = 0,
};

pub const Limiter = struct {
    entries: [max_entries]Entry = @splat(.{}),

    pub fn isBanned(self: *const Limiter, addr: std.Io.net.IpAddress, now_ns: i96) bool {
        const key = IpKey.fromAddress(addr);
        for (self.entries) |entry| {
            if (entry.active and entry.key.eql(key)) {
                return now_ns < entry.ban_until_ns;
            }
        }
        return false;
    }

    pub fn recordFailure(self: *Limiter, addr: std.Io.net.IpAddress, now_ns: i96) void {
        const key = IpKey.fromAddress(addr);
        const entry = self.findOrAlloc(key, now_ns);
        entry.last_seen_ns = now_ns;
        if (now_ns - entry.window_start_ns >= window_ns) {
            entry.window_start_ns = now_ns;
            entry.failures = 0;
        }
        entry.failures += 1;
        if (entry.failures >= max_failures) {
            const shift: u4 = @intCast(@min(entry.ban_level, max_ban_shift));
            const duration = base_ban_ns << shift;
            entry.ban_until_ns = now_ns + duration;
            entry.ban_level = @min(entry.ban_level + 1, max_ban_shift);
            entry.failures = 0;
            entry.window_start_ns = now_ns;
        }
    }

    pub fn recordSuccess(self: *Limiter, addr: std.Io.net.IpAddress) void {
        const key = IpKey.fromAddress(addr);
        for (&self.entries) |*entry| {
            if (entry.active and entry.key.eql(key)) {
                entry.* = .{};
                return;
            }
        }
    }

    fn findOrAlloc(self: *Limiter, key: IpKey, now_ns: i96) *Entry {
        var evict_idx: usize = 0;
        var oldest_seen: i96 = std.math.maxInt(i96);
        for (&self.entries, 0..) |*entry, i| {
            if (entry.active and entry.key.eql(key)) return entry;
            if (!entry.active) {
                entry.* = .{ .active = true, .key = key, .window_start_ns = now_ns, .last_seen_ns = now_ns };
                return entry;
            }
            if (entry.last_seen_ns < oldest_seen) {
                oldest_seen = entry.last_seen_ns;
                evict_idx = i;
            }
        }
        self.entries[evict_idx] = .{
            .active = true,
            .key = key,
            .window_start_ns = now_ns,
            .last_seen_ns = now_ns,
        };
        return &self.entries[evict_idx];
    }
};

test "auth_rate bans IP after 10 failures/min with exponential backoff and clears on success" {
    var limiter: Limiter = .{};
    const ip_a = try std.Io.net.IpAddress.parse("127.0.0.1", 40001);
    const ip_a_other_port = try std.Io.net.IpAddress.parse("127.0.0.1", 40002);
    const ip_b = try std.Io.net.IpAddress.parse("127.0.0.2", 40001);

    const t0: i96 = 1_000_000_000;
    for (0..9) |i| {
        limiter.recordFailure(ip_a, t0 + @as(i96, @intCast(i)) * std.time.ns_per_s);
        try std.testing.expect(!limiter.isBanned(ip_a_other_port, t0 + 10 * std.time.ns_per_s));
    }
    limiter.recordFailure(ip_a, t0 + 10 * std.time.ns_per_s);
    try std.testing.expect(limiter.isBanned(ip_a_other_port, t0 + 10 * std.time.ns_per_s));
    try std.testing.expect(limiter.isBanned(ip_a, t0 + 69 * std.time.ns_per_s));
    try std.testing.expect(!limiter.isBanned(ip_a, t0 + 70 * std.time.ns_per_s));
    try std.testing.expect(!limiter.isBanned(ip_b, t0 + 10 * std.time.ns_per_s));

    // Second offense doubles ban to 120s.
    const t1 = t0 + 71 * std.time.ns_per_s;
    for (0..10) |_| {
        limiter.recordFailure(ip_a, t1);
    }
    try std.testing.expect(limiter.isBanned(ip_a, t1 + 119 * std.time.ns_per_s));
    try std.testing.expect(!limiter.isBanned(ip_a, t1 + 120 * std.time.ns_per_s));

    limiter.recordSuccess(ip_a);
    try std.testing.expect(!limiter.isBanned(ip_a, t1 + 10));
}
