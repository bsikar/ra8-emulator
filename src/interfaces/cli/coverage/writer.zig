//! Host file export for CLI coverage reports (`--coverage-lcov`, `--coverage-json`, `--coverage-mcdc`).
//!
//! All host file I/O for coverage reports lives exclusively here under `src/interfaces/cli/coverage/`
//! so `src/session/coverage/` stays 100% free of host filesystem tokens (ADR 0004 D20).
const std = @import("std");

const cpu_coverage = @import("ra8_chip").core.cpu.coverage;
const elf = @import("ra8_board").image.elf;
const flags = @import("flags.zig");
const ra8_session = @import("ra8_session");

const session_coverage = ra8_session.step_hook.coverage;

/// Write all coverage reports requested by `options` at the end of a run.
pub fn writeReports(
    allocator: std.mem.Allocator,
    io: std.Io,
    image: ?elf.Image,
    recorder: *const cpu_coverage.Recorder,
    mcdc: ?*const cpu_coverage.McdcTracker,
    options: flags.Options,
) !void {
    if (!options.wanted()) return;

    if (options.lcov != null or options.json != null) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const blocks = try alloc.alloc(cpu_coverage.recorder.BlockHit, recorder.blocks_used);
        const branches = try alloc.alloc(cpu_coverage.recorder.BranchHit, recorder.branches_used);
        const snap = recorder.snapshot(blocks, branches);
        const mcdc_sum: ?cpu_coverage.mcdc.Summary = if (mcdc) |t| t.summary() else null;

        var report = try session_coverage.mapper.build(alloc, image, snap, mcdc_sum);
        defer report.deinit(alloc);

        if (options.lcov) |path| {
            try writeLcovFile(io, path, &report);
        }
        if (options.json) |path| {
            try writeJsonFile(io, path, &report);
        }
    }

    if (options.mcdc) |path| {
        const empty: cpu_coverage.McdcTracker = .{};
        try writeMcdcFile(io, path, mcdc orelse &empty);
    }
}

/// Write a mapped coverage report in LCOV `.info` format to `path`.
pub fn writeLcovFile(io: std.Io, path: []const u8, report: *const session_coverage.mapper.MappedReport) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try session_coverage.lcov.write(&file_writer.interface, report, null);
    try file_writer.interface.flush();
}

/// Write a mapped coverage report in structured JSON format to `path`.
pub fn writeJsonFile(io: std.Io, path: []const u8, report: *const session_coverage.mapper.MappedReport) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try session_coverage.json_report.write(&file_writer.interface, report);
    try file_writer.interface.writeByte('\n');
    try file_writer.interface.flush();
}

/// Write a DO-178C Level B / IEC 61508 SIL 3 MC/DC verification report JSON to `path`.
pub fn writeMcdcFile(io: std.Io, path: []const u8, tracker: *const cpu_coverage.McdcTracker) !void {
    const file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try session_coverage.mcdc_report.write(&file_writer.interface, tracker);
    try file_writer.interface.writeByte('\n');
    try file_writer.interface.flush();
}

// --- tests ---

test "writeReports writes valid LCOV, JSON, and MC/DC files to disk" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);

    const lcov_path = try std.fs.path.join(alloc, &.{ dir_path, "cov.info" });
    defer alloc.free(lcov_path);
    const json_path = try std.fs.path.join(alloc, &.{ dir_path, "cov.json" });
    defer alloc.free(json_path);
    const mcdc_path = try std.fs.path.join(alloc, &.{ dir_path, "mcdc.json" });
    defer alloc.free(mcdc_path);

    var rec: cpu_coverage.Recorder = .{};
    rec.enable();
    rec.recordBlock(0x0200_0100);
    rec.recordBranch(0x0200_0104, true);

    var mcdc: cpu_coverage.McdcTracker = .{};
    mcdc.enable();
    mcdc.recordConditionOutcome(7, 2, 0b11, true);
    mcdc.recordConditionOutcome(7, 2, 0b10, false);
    mcdc.recordConditionOutcome(7, 2, 0b01, false);

    try writeReports(alloc, io, null, &rec, &mcdc, .{
        .lcov = lcov_path,
        .json = json_path,
        .mcdc = mcdc_path,
    });

    const json_bytes = try std.Io.Dir.cwd().readFileAlloc(io, json_path, alloc, .limited(64 * 1024));
    defer alloc.free(json_bytes);
    const json_parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{});
    defer json_parsed.deinit();
    const summary = json_parsed.value.object.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 1), summary.get("unmapped_blocks").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("mcdc_decisions_covered").?.integer);

    const mcdc_bytes = try std.Io.Dir.cwd().readFileAlloc(io, mcdc_path, alloc, .limited(64 * 1024));
    defer alloc.free(mcdc_bytes);
    const mcdc_parsed = try std.json.parseFromSlice(std.json.Value, alloc, mcdc_bytes, .{});
    defer mcdc_parsed.deinit();
    try std.testing.expect(mcdc_parsed.value.object.get("passed").?.bool);

    const lcov_bytes = try std.Io.Dir.cwd().readFileAlloc(io, lcov_path, alloc, .limited(64 * 1024));
    defer alloc.free(lcov_bytes);
    try std.testing.expectEqual(@as(usize, 0), lcov_bytes.len);

    // Also test non-empty LCOV export directly via writeLcovFile
    var lines = [_]session_coverage.mapper.LineCoverage{.{ .line = 10, .hits = 3 }};
    var files = [_]session_coverage.mapper.FileCoverage{.{
        .path = @constCast("src/main.zig"),
        .functions = &.{},
        .lines = &lines,
        .branches = &.{},
        .lines_found = 1,
        .lines_hit = 1,
        .functions_found = 0,
        .functions_hit = 0,
        .branches_found = 0,
        .branches_hit = 0,
    }};
    const mapped: session_coverage.mapper.MappedReport = .{
        .files = &files,
        .totals = .{ .files = 1, .lines_found = 1, .lines_hit = 1 },
    };
    try writeLcovFile(io, lcov_path, &mapped);
    const lcov_written = try std.Io.Dir.cwd().readFileAlloc(io, lcov_path, alloc, .limited(64 * 1024));
    defer alloc.free(lcov_written);
    try std.testing.expect(std.mem.indexOf(u8, lcov_written, "SF:src/main.zig\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lcov_written, "DA:10,3\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, lcov_written, "end_of_record\n") != null);
}
