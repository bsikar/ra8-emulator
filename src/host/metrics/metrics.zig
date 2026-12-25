//! Allocation-free process health sampling (RA8EMU-1239).
const builtin = @import("builtin");
const std = @import("std");

pub const linux = @import("linux.zig");
pub const macos = @import("macos.zig");
const windows = @import("windows.zig");

const platform = switch (builtin.os.tag) {
    .macos => macos,
    .linux => linux,
    .windows => windows,
    else => struct {
        pub fn read() !Raw {
            return error.Unsupported;
        }
    },
};
pub const Raw = struct {
    cpu_ns: u64 = 0,
    cores: u32 = 1,
    footprint: u64 = 0,
    peak_footprint: u64 = 0,
    rss: u64 = 0,
    vsz: u64 = 0,
    swap: u64 = 0,
    swap_available: bool = false,
    threads: u32 = 0,
};
pub const Sample = struct {
    /// 100% is one fully occupied host CPU; total is machine normalized.
    cpu_percent: f64 = 0,
    cpu_total_percent: f64 = 0,
    footprint: u64 = 0,
    peak_footprint: u64 = 0,
    rss: u64 = 0,
    vsz: u64 = 0,
    swap: u64 = 0,
    swap_available: bool = false,
    threads: u32 = 0,
};
pub const capacity = 120;
pub const interval_ns = 500_000_000;
pub const Sampler = struct {
    current: ?Sample = null,
    history: [capacity]Sample = @splat(.{}),
    head: usize = 0,
    count: usize = 0,
    previous: ?Raw = null,
    previous_ns: u64 = 0,
    attempted_ns: ?u64 = null,
    available: bool = false,

    pub fn refresh(self: *Sampler, now_ns: u64) void {
        if (self.attempted_ns) |last| if (now_ns -| last < interval_ns) return;
        self.attempted_ns = now_ns;
        const raw = platform.read() catch {
            self.available = false;
            return;
        };
        self.record(raw, now_ns);
    }

    /// Public so deterministic counters, reset and rollover can be tested.
    pub fn record(self: *Sampler, raw: Raw, now_ns: u64) void {
        var sample = Sample{
            .footprint = raw.footprint,
            .peak_footprint = raw.peak_footprint,
            .rss = raw.rss,
            .vsz = raw.vsz,
            .swap = raw.swap,
            .swap_available = raw.swap_available,
            .threads = raw.threads,
        };
        if (self.previous) |old| {
            const elapsed = now_ns -| self.previous_ns;
            if (elapsed > 0 and raw.cpu_ns >= old.cpu_ns) {
                const cpu_ns: f64 = @floatFromInt(raw.cpu_ns - old.cpu_ns);
                const elapsed_ns: f64 = @floatFromInt(elapsed);
                sample.cpu_percent = cpu_ns * 100 / elapsed_ns;
                sample.cpu_total_percent = sample.cpu_percent / @as(f64, @floatFromInt(@max(raw.cores, 1)));
            }
        }
        if (self.current) |old| sample.peak_footprint = @max(sample.peak_footprint, old.peak_footprint);
        sample.peak_footprint = @max(sample.peak_footprint, sample.footprint);
        self.previous = raw;
        self.previous_ns = now_ns;
        self.current = sample;
        self.available = true;
        self.history[self.head] = sample;
        self.head = (self.head + 1) % capacity;
        self.count = @min(self.count + 1, capacity);
    }

    pub fn at(self: *const Sampler, index: usize) Sample {
        if (self.count == 0) return .{};
        const start = (self.head + capacity - self.count) % capacity;
        return self.history[(start + (index % capacity)) % capacity];
    }
};

const metrics = @This();

test "process CPU uses elapsed time while resident memory and threads refresh" {
    var sampler: metrics.Sampler = .{};
    sampler.record(.{ .cpu_ns = 1_000_000_000, .rss = 300, .threads = 2 }, 1_000_000_000);
    const first = sampler.current orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 0), first.cpu_percent);
    sampler.record(.{ .cpu_ns = 2_000_000_000, .rss = 100, .threads = 3 }, 1_500_000_000);
    const sample = sampler.current orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 200), sample.cpu_percent);
    try std.testing.expectEqual(@as(u64, 100), sample.rss);
    try std.testing.expectEqual(@as(u32, 3), sample.threads);
}

test "counter reset produces a zero CPU sample" {
    var sampler: metrics.Sampler = .{};
    sampler.record(.{ .cpu_ns = 10_000 }, 100_000);
    sampler.record(.{ .cpu_ns = 0 }, 200_000);
    const cur = sampler.current orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(f64, 0), cur.cpu_percent);
}

test "live host sampler supplies memory and threads" {
    var sampler: metrics.Sampler = .{};
    sampler.refresh(1_000_000_000);
    const cur = sampler.current orelse return error.TestUnexpectedResult;
    try std.testing.expect(cur.rss > 0);
    try std.testing.expect(cur.threads > 0);
    sampler.refresh(1_100_000_000);
    try std.testing.expectEqual(@as(u64, 1_000_000_000), sampler.previous_ns);
}

fn processCpu(usage: std.c.rusage) u64 {
    const u_sec: u64 = @intCast(@max(usage.utime.sec, 0));
    const s_sec: u64 = @intCast(@max(usage.stime.sec, 0));
    const u_usec: u64 = @intCast(@max(usage.utime.usec, 0));
    const s_usec: u64 = @intCast(@max(usage.stime.usec, 0));
    return (u_sec + s_sec) * 1_000_000_000 + (u_usec + s_usec) * 1000;
}

test "Darwin process CPU counter agrees with getrusage across real work" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var usage: std.c.rusage = undefined;
    var sampler: metrics.Sampler = .{};
    sampler.refresh(0);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getrusage(0, &usage));
    const before = processCpu(usage);
    const began = std.Io.Timestamp.now(std.testing.io, .awake);
    var elapsed: u64 = 0;
    var work: u64 = 1;
    while (elapsed < metrics.interval_ns) {
        for (0..10000) |_| {
            work = work *% 6364136223846793005 +% 1;
        }
        std.mem.doNotOptimizeAway(work);
        elapsed = @intCast(began.untilNow(std.testing.io, .awake).nanoseconds);
    }
    sampler.refresh(elapsed);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getrusage(0, &usage));
    const cur = sampler.current orelse return error.TestUnexpectedResult;
    const cpu_ns = processCpu(usage) -| before;
    const reported_ns = cur.cpu_percent * @as(f64, @floatFromInt(elapsed)) / 100;
    try std.testing.expectApproxEqAbs(@as(f64, @floatFromInt(cpu_ns)), reported_ns, 20_000_000);
    try std.testing.expect(cpu_ns > 0);
    try std.testing.expect(cur.rss <= @as(u64, @intCast(@max(usage.maxrss, 0))) + 65536);
    std.debug.print(
        "native CPU evidence: getrusage={d}ns sampled={d:.0}ns RSS={d} peakRSS={d}\n",
        .{ cpu_ns, reported_ns, cur.rss, usage.maxrss },
    );
}

test "sampler ring wraparound, peak monotonicity, zero-core guard, and large index stay safe" {
    var sampler: metrics.Sampler = .{};
    try std.testing.expectEqual(@as(u64, 0), sampler.at(0).rss);
    try std.testing.expectEqual(@as(u64, 0), sampler.at(std.math.maxInt(usize)).rss);
    for (0..metrics.capacity + 10) |i| {
        const fp: u64 = if (i == 5) 9999 else @intCast(i + 1);
        sampler.record(.{
            .cpu_ns = @as(u64, @intCast(i)) * 500_000_000,
            .cores = 0,
            .footprint = fp,
            .rss = @intCast(i + 100),
        }, @as(u64, @intCast(i + 1)) * 1_000_000_000);
    }
    try std.testing.expectEqual(metrics.capacity, sampler.count);
    try std.testing.expectEqual(@as(u64, 110), sampler.at(0).rss);
    try std.testing.expectEqual(@as(u64, 100 + metrics.capacity + 9), sampler.at(metrics.capacity - 1).rss);
    try std.testing.expectEqual(@as(u64, 9999), sampler.at(metrics.capacity - 1).peak_footprint);
    try std.testing.expect(std.math.isFinite(sampler.at(metrics.capacity - 1).cpu_total_percent));
    _ = sampler.at(std.math.maxInt(usize));
}

test {
    _ = linux;
    _ = macos;
}
