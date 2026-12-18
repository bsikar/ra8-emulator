//! `ra8_emulator sweep`: run the synthetic weight-streaming workload, a real
//! guest image (`elf.zig`), or the batched Marian NMT decode workload
//! (`nmt.zig`) across every configuration the RA8P1 OSPI and SDRAM controllers
//! support, and write a requirements report as a table or JSON.
const std = @import("std");

const matrix = @import("ra8_board").sizing.matrix;
const ra8_board = @import("ra8_board");
const sweep = @import("ra8_board").sizing.sweep;
const sweep_elf = @import("elf.zig");
const sweep_nmt = @import("nmt.zig");
const sweep_report = @import("report.zig");
const sweep_table = @import("table.zig");
const workload = @import("ra8_board").sizing.workload;

pub const usage =
    \\usage: ra8_emulator sweep [--weights-mib N] [--activations-kib N] [--passes N]
    \\                          [--target-ms N] [--report table|json]
    \\       ra8_emulator sweep --elf PATH (--stop-sym NAME N | --ms N) [--part ra8d2|ra8p1]
    \\                          [--target-ms N] [--report table|json]
    \\       ra8_emulator sweep --nmt [--part ra8p1|ra8d2] [--batch 1|8|32|64|all]
    \\                          [--placement ospi|sdram|both] [--compute m85|u55|both]
    \\                          [--shortlist N] [--config summary|all]
    \\                          [--target-ms N] [--report table|json]
    \\
;

pub const Options = struct {
    job: workload.Synthetic = .{},
    elf: ?sweep_elf.Job = null,
    nmt: ?sweep_nmt.Job = null,
    target_ns: ?u64 = null,
    json: bool = false,
};

const ParseState = struct {
    options: Options = .{},
    guest: sweep_elf.Job = .{ .path = "" },
    nmt_job: sweep_nmt.Job = .{},
    synthetic: bool = false,
    asked_nmt: bool = false,
    asked_part: ?[]const u8 = null,
};

/// The flags after `sweep`, each a name and a value (`--nmt` takes none;
/// `--stop-sym` takes two).
pub fn parse(args: anytype) !Options {
    var st: ParseState = .{};
    var index: usize = 0;
    while (index < args.len) {
        const flag: []const u8 = args[index];
        if (std.mem.eql(u8, flag, "--nmt")) {
            st.asked_nmt = true;
            index += 1;
            continue;
        }
        if (index + 1 >= args.len) return error.BadArguments;
        const value: []const u8 = args[index + 1];
        index += 2;
        try parseFlag(&st, args, &index, flag, value);
    }
    return finalize(&st);
}

fn parseFlag(st: *ParseState, args: anytype, index: *usize, flag: []const u8, value: []const u8) !void {
    if (try commonFlag(st, flag, value)) return;
    if (try guestFlag(st, args, index, flag, value)) return;
    if (try nmtFlag(&st.nmt_job, flag, value)) {
        st.asked_nmt = true;
        return;
    }
    try syntheticFlag(&st.options.job, flag, value);
    st.synthetic = true;
}

fn commonFlag(st: *ParseState, flag: []const u8, value: []const u8) !bool {
    if (std.mem.eql(u8, flag, "--report")) {
        st.options.json = try parseReport(value);
        return true;
    }
    if (std.mem.eql(u8, flag, "--part")) {
        if (!std.mem.eql(u8, value, "ra8d2") and !std.mem.eql(u8, value, "ra8p1")) return error.BadArguments;
        st.asked_part = value;
        return true;
    }
    if (std.mem.eql(u8, flag, "--target-ms")) {
        const number = std.fmt.parseInt(u64, value, 10) catch return error.BadArguments;
        st.options.target_ns = std.math.mul(u64, number, 1_000_000) catch return error.BadArguments;
        return true;
    }
    return false;
}

fn guestFlag(st: *ParseState, args: anytype, index: *usize, flag: []const u8, value: []const u8) !bool {
    if (std.mem.eql(u8, flag, "--elf")) {
        st.guest.path = value;
        return true;
    }
    if (std.mem.eql(u8, flag, "--stop-sym")) {
        if (index.* >= args.len) return error.BadArguments;
        _ = std.fmt.parseInt(u64, args[index.*], 10) catch return error.BadArguments;
        st.guest.stop_sym = value;
        st.guest.stop_count = args[index.*];
        index.* += 1;
        return true;
    }
    if (std.mem.eql(u8, flag, "--ms")) {
        _ = std.fmt.parseInt(u64, value, 10) catch return error.BadArguments;
        st.guest.ms = value;
        return true;
    }
    return false;
}

fn parseReport(value: []const u8) !bool {
    if (std.mem.eql(u8, value, "json")) return true;
    if (std.mem.eql(u8, value, "table")) return false;
    return error.BadArguments;
}

fn finalize(st: *ParseState) !Options {
    st.options.job.validate() catch return error.BadArguments;
    const asked_guest = st.guest.path.len != 0 or st.guest.stop_sym != null or st.guest.ms != null;
    if (st.asked_nmt) {
        if (asked_guest or st.synthetic) return error.BadArguments;
        if (st.asked_part) |part| st.nmt_job.part = part;
        try st.nmt_job.validate();
        st.options.nmt = st.nmt_job;
        return st.options;
    }
    if (st.asked_part) |part| st.guest.part = part;
    const has_part = st.asked_part != null and !std.mem.eql(u8, st.guest.part, "ra8d2");
    if (!asked_guest and !has_part) return st.options;
    const one_end = (st.guest.stop_sym != null) != (st.guest.ms != null);
    if (st.synthetic or st.guest.path.len == 0 or !one_end) return error.BadArguments;
    st.options.elf = st.guest;
    return st.options;
}

fn nmtFlag(job: *sweep_nmt.Job, flag: []const u8, value: []const u8) !bool {
    if (std.mem.eql(u8, flag, "--batch")) {
        job.batches = try parseBatch(value);
        return true;
    }
    if (std.mem.eql(u8, flag, "--placement")) {
        job.placement = try parsePlacement(value);
        return true;
    }
    if (std.mem.eql(u8, flag, "--compute")) {
        job.compute = try parseCompute(value);
        return true;
    }
    if (std.mem.eql(u8, flag, "--shortlist")) {
        job.shortlist_per_bubble = std.fmt.parseInt(u32, value, 10) catch return error.BadArguments;
        return true;
    }
    if (std.mem.eql(u8, flag, "--config")) {
        job.all_configs = try parseConfigMode(value);
        return true;
    }
    return false;
}

fn parseBatch(value: []const u8) !sweep_nmt.BatchSet {
    if (std.mem.eql(u8, value, "all")) return .all;
    const b = std.fmt.parseInt(u16, value, 10) catch return error.BadArguments;
    return .{ .one = b };
}

fn parsePlacement(value: []const u8) !sweep_nmt.PlacementSet {
    if (std.mem.eql(u8, value, "both")) return .both;
    if (std.mem.eql(u8, value, "ospi")) return .ospi;
    if (std.mem.eql(u8, value, "sdram")) return .sdram;
    return error.BadArguments;
}

fn parseCompute(value: []const u8) !sweep_nmt.ComputeSet {
    if (std.mem.eql(u8, value, "both")) return .both;
    if (std.mem.eql(u8, value, "m85")) return .m85;
    if (std.mem.eql(u8, value, "u55")) return .u55;
    return error.BadArguments;
}

fn parseConfigMode(value: []const u8) !bool {
    if (std.mem.eql(u8, value, "all")) return true;
    if (std.mem.eql(u8, value, "summary")) return false;
    return error.BadArguments;
}

fn syntheticFlag(job: *workload.Synthetic, flag: []const u8, value: []const u8) !void {
    const number = std.fmt.parseInt(u64, value, 10) catch return error.BadArguments;
    if (std.mem.eql(u8, flag, "--weights-mib")) {
        job.weights_bytes = std.math.mul(u64, number, workload.mib) catch return error.BadArguments;
    } else if (std.mem.eql(u8, flag, "--activations-kib")) {
        job.activations_bytes = std.math.mul(u64, number, workload.kib) catch return error.BadArguments;
    } else if (std.mem.eql(u8, flag, "--passes")) {
        job.passes = std.math.cast(u32, number) orelse return error.BadArguments;
    } else return error.BadArguments;
}

/// The whole command: argv[0] is the program, argv[1] is "sweep".
pub fn run(io: std.Io, env: *const std.process.Environ.Map, argv: anytype) !u8 {
    const options = parse(argv[2..]) catch {
        try std.Io.File.stderr().writeStreamingAll(io, usage);
        return 2;
    };
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    if (options.nmt) |nmt_job| {
        try sweep_nmt.emit(&stdout.interface, nmt_job, options.target_ns, options.json);
        try stdout.interface.flush();
        return 0;
    }
    var rows: [matrix.count]sweep.Row = undefined;
    if (options.elf) |guest| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        sweep_elf.all(arena.allocator(), io, env, guest, options.target_ns, &rows) catch |err| {
            std.debug.print("sweep: running {s} failed: {s}\n", .{ guest.path, @errorName(err) });
            return 1;
        };
    } else try sweep.all(options.job, options.target_ns, &rows);
    try emit(&stdout.interface, options, &rows);
    try stdout.interface.flush();
    return 0;
}

/// The report the options asked for, over `out`.
pub fn emit(out: anytype, options: Options, rows: []const sweep.Row) !void {
    const source: sweep_report.Source = if (options.elf) |guest|
        .{ .elf = guest.path }
    else
        .{ .synthetic = options.job };
    if (options.json) return sweep_report.document(out, source, options.target_ns, rows);
    try sweep_table.write(out, source, options.target_ns, rows);
}

const sizing = ra8_board.sizing;

test "the sweep flags set the workload, the target and the form" {
    const options = try parse(&[_][]const u8{
        "--weights-mib", "8", "--activations-kib", "512", "--passes", "3", "--target-ms", "40", "--report", "json",
    });
    try std.testing.expectEqual(@as(u64, 8 * sizing.workload.mib), options.job.weights_bytes);
    try std.testing.expectEqual(@as(u64, 512 * sizing.workload.kib), options.job.activations_bytes);
    try std.testing.expectEqual(@as(u32, 3), options.job.passes);
    try std.testing.expectEqual(@as(?u64, 40_000_000), options.target_ns);
    try std.testing.expect(options.json);
    const plain = try parse(&[_][]const u8{});
    try std.testing.expect(!plain.json);
    try std.testing.expectEqual(@as(?u64, null), plain.target_ns);
}

test "a bad sweep flag is refused" {
    const bad = [_][]const []const u8{
        &.{"--passes"},
        &.{ "--passes", "0" },
        &.{ "--frobs", "1" },
        &.{ "--report", "xml" },
        &.{ "--weights-mib", "512" },
    };
    for (bad) |args| {
        try std.testing.expectError(error.BadArguments, parse(args));
    }
}

fn sweepRows(job: sizing.workload.Synthetic, target: ?u64) ![sizing.matrix.count]sizing.sweep.Row {
    var out: [sizing.matrix.count]sizing.sweep.Row = undefined;
    try sizing.sweep.all(job, target, &out);
    return out;
}

test "the JSON report parses and carries the requirements" {
    var options = try parse(&[_][]const u8{
        "--weights-mib",
        "1",
        "--activations-kib",
        "64",
        "--target-ms",
        "10",
        "--report",
        "json",
    });
    options.job.weights_bytes = 256 * sizing.workload.kib;
    const table = try sweepRows(options.job, options.target_ns);
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try emit(&buffer.writer, options, &table);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buffer.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try std.testing.expectEqualStrings("memory_sizing", root.get("report").?.string);
    const needs = root.get("requirements").?.object;
    try std.testing.expectEqual(@as(i64, 256 * 1024), needs.get("flash_high_water_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 1024 * 1024), needs.get("flash_min_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, 1024 * 1024), needs.get("sdram_min_bytes").?.integer);
    try std.testing.expectEqual(@as(usize, sizing.matrix.count), root.get("configs").?.array.items.len);
    const first = root.get("configs").?.array.items[0].object;
    try std.testing.expectEqual(@as(i64, 1), first.get("ospi_width_bits").?.integer);
    try std.testing.expect(first.get("memory_stall_ns").?.integer > 0);
}

test "the table names the minimums and one line per configuration" {
    var options = try parse(&[_][]const u8{ "--activations-kib", "64" });
    options.job.weights_bytes = 256 * sizing.workload.kib;
    const table = try sweepRows(options.job, null);
    var buffer: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buffer.deinit();
    try emit(&buffer.writer, options, &table);
    const text = buffer.written();
    try std.testing.expect(
        std.mem.indexOf(u8, text, "flash: high water 262144 bytes, minimum with 25% headroom 1 MiB\n") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, text, "  x1  41.66 MHz  x8   66.50 MHz CL2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "slowest that meets the target: no target given\n") != null);
    try std.testing.expectEqual(@as(usize, sizing.matrix.count + 8), std.mem.count(u8, text, "\n"));
}
