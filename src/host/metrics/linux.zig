//! Process CPU, resident memory and thread counters parsed in fixed buffers.
const std = @import("std");

const Raw = @import("metrics.zig").Raw;

extern "c" fn sysconf(c_int) c_long;
/// _SC_NPROCESSORS_ONLN, the same value in glibc and musl.
const sc_nprocessors_onln = 84;
pub fn read() !Raw {
    var stat_buf: [4096]u8 = undefined;
    var status_buf: [16384]u8 = undefined;
    const stat = try readFile("/proc/self/stat", &stat_buf);
    const status = try readFile("/proc/self/status", &status_buf);
    const ticks = sysconf(2); // _SC_CLK_TCK
    if (ticks <= 0) return error.Unavailable;
    var raw = try parse(stat, status, @intCast(ticks));
    const online = sysconf(sc_nprocessors_onln); // so cpu_total_percent is machine normalized
    if (online > 0) raw.cores = @intCast(@min(online, std.math.maxInt(u32)));
    return raw;
}
fn readFile(path: [*:0]const u8, into: []u8) ![]const u8 {
    const rc = std.os.linux.open(path, .{ .CLOEXEC = true }, 0);
    if (std.os.linux.errno(rc) != .SUCCESS) return error.Unavailable;
    const fd: std.posix.fd_t = @intCast(rc);
    defer _ = std.os.linux.close(fd);
    const n = try std.posix.read(fd, into);
    return into[0..n];
}
pub fn parse(stat: []const u8, status: []const u8, ticks: u64) !Raw {
    if (ticks == 0) return error.Unavailable;
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.InvalidStat;
    var fields = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    var raw: Raw = .{};
    var index: usize = 3;
    var cpu: u64 = 0;
    while (fields.next()) |field| : (index += 1) {
        if (index == 14 or index == 15) cpu +|= try std.fmt.parseInt(u64, field, 10);
    }
    if (index <= 15) return error.InvalidStat;
    raw.cpu_ns = cpu *| 1_000_000_000 / ticks;
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const name = words.next() orelse continue;
        const number = words.next() orelse continue;
        const value = std.fmt.parseInt(u64, number, 10) catch continue;
        applyStatus(&raw, name, value);
    }
    raw.footprint = raw.rss;
    return raw;
}

/// One `/proc/self/status` line: the sizes are in kB, `Threads` is a count.
fn applyStatus(raw: *Raw, name: []const u8, value: u64) void {
    const bytes = value *| 1024;
    if (std.mem.eql(u8, name, "VmRSS:")) raw.rss = bytes;
    if (std.mem.eql(u8, name, "VmSize:")) raw.vsz = bytes;
    if (std.mem.eql(u8, name, "VmHWM:")) raw.peak_footprint = bytes;
    if (std.mem.eql(u8, name, "VmSwap:")) {
        raw.swap = bytes;
        raw.swap_available = true;
    }
    if (std.mem.eql(u8, name, "Threads:")) raw.threads = @intCast(@min(value, std.math.maxInt(u32)));
}

const linux = @This();

test "proc parser handles parentheses in command name and byte units" {
    const raw = try linux.parse(
        "1 (worker ) name) R 0 0 0 0 0 0 0 0 0 0 25 50 0 0",
        "VmRSS:\t12 kB\nVmSize: 90 kB\nVmHWM: 14 kB\nVmSwap: 2 kB\nThreads: 7\n",
        100,
    );
    try std.testing.expectEqual(@as(u64, 750_000_000), raw.cpu_ns);
    try std.testing.expectEqual(@as(u64, 12 * 1024), raw.rss);
    try std.testing.expectEqual(@as(u32, 7), raw.threads);
    try std.testing.expectEqual(@as(u64, 90 * 1024), raw.vsz);
    try std.testing.expectEqual(@as(u64, 14 * 1024), raw.peak_footprint);
    try std.testing.expectEqual(@as(u64, 2 * 1024), raw.swap);
    try std.testing.expect(raw.swap_available);
    try std.testing.expectEqual(@as(u64, 12 * 1024), raw.footprint);
    try std.testing.expectError(error.InvalidStat, linux.parse("broken", "", 100));
    try std.testing.expectError(error.Unavailable, linux.parse("1 (x)", "", 0));
}
