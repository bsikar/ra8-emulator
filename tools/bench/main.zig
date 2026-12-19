//! `zig build bench`: reproducible CPU/memory/BlockCache benchmark harness (RA8EMU-1417).
const builtin = @import("builtin");
const std = @import("std");

const runner = @import("runner.zig");
const workloads = @import("workloads.zig");

const Config = struct {
    scale: u64 = 1,
    filter: ?[]const u8 = null,
    fast_mem: bool = true,
};

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(alloc);
    const cfg = try parseArgs(argv[1..]);

    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buf);
    const out = &stdout.interface;

    try out.print(
        "ra8-emulator bench (mode={s}, scale={d}, fast_mem={}, ref=480MHz/1GHz)\n",
        .{ @tagName(builtin.mode), cfg.scale, cfg.fast_mem },
    );
    try out.print(
        "{s:<14} {s:>10} {s:>9} {s:>8} {s:>8} {s:>8} {s:>8} {s:>9} {s:>6} {s:>7}\n",
        .{ "workload", "retired", "ms", "MIPS", "x480MHz", "x1GHz", "formed", "reused", "stale", "dropped" },
    );

    var total_retired: u64 = 0;
    var total_ns: u64 = 0;
    var ran: usize = 0;
    for (workloads.all) |spec| {
        if (cfg.filter) |want| {
            if (!std.mem.eql(u8, spec.name, want)) continue;
        }
        const res = try runner.run(alloc, init.io, spec, cfg.scale, cfg.fast_mem);
        total_retired += res.retired;
        total_ns += res.elapsed_ns;
        ran += 1;
        const ms = @as(f64, @floatFromInt(res.elapsed_ns)) / 1_000_000.0;
        try out.print(
            "{s:<14} {d:>10} {d:>9.2} {d:>8.2} {d:>7.4}x {d:>7.4}x {d:>8} {d:>9} {d:>6} {d:>7}\n",
            .{
                res.name,
                res.retired,
                ms,
                res.mips,
                res.ratio_480mhz,
                res.ratio_1ghz,
                res.formed,
                res.reused,
                res.stale,
                res.dropped,
            },
        );
    }
    if (ran == 0) return error.UnknownWorkload;
    try printTotal(out, total_retired, total_ns);
    try out.flush();
}

fn printTotal(out: *std.Io.Writer, retired: u64, elapsed_ns: u64) !void {
    const secs = @as(f64, @floatFromInt(@max(elapsed_ns, 1))) / 1_000_000_000.0;
    const mips = @as(f64, @floatFromInt(retired)) / secs / 1_000_000.0;
    const ms = @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0;
    try out.print(
        "{s:<14} {d:>10} {d:>9.2} {d:>8.2} {d:>7.4}x {d:>7.4}x\n",
        .{ "TOTAL", retired, ms, mips, mips / runner.ref_mhz_480, mips / runner.ref_mhz_1000 },
    );
}

fn parseArgs(args: []const []const u8) !Config {
    var cfg: Config = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--scale") and i + 1 < args.len) {
            i += 1;
            cfg.scale = try std.fmt.parseInt(u64, args[i], 10);
            if (cfg.scale == 0) return error.InvalidScale;
        } else if (std.mem.eql(u8, arg, "--workload") and i + 1 < args.len) {
            i += 1;
            cfg.filter = args[i];
        } else if (std.mem.eql(u8, arg, "--no-fast")) {
            cfg.fast_mem = false;
        } else {
            return error.UnknownArg;
        }
    }
    return cfg;
}
