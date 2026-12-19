//! LCOV `.info` tracefile formatter (ADR 0004 D20: pure stream writer).
//!
//! Emits standard `TN:`, `SF:`, `FN:`, `FNDA:`, `FNF:`, `FNH:`, `BRDA:`,
//! `BRF:`, `BRH:`, `DA:`, `LF:`, `LH:`, and `end_of_record` records.
const std = @import("std");

const mapper = @import("mapper.zig");

/// Emit a complete LCOV `.info` document for `report` to `out`.
pub fn write(out: *std.Io.Writer, report: *const mapper.MappedReport, test_name: ?[]const u8) !void {
    if (test_name) |name| {
        try out.print("TN:{s}\n", .{name});
    }
    for (report.files) |entry| {
        try writeRecord(out, entry);
    }
}

fn writeRecord(out: *std.Io.Writer, entry: mapper.FileCoverage) !void {
    try out.print("SF:{s}\n", .{entry.path});
    for (entry.functions) |fn_cov| {
        try out.print("FN:{d},{s}\n", .{ fn_cov.start_line, fn_cov.name });
    }
    for (entry.functions) |fn_cov| {
        try out.print("FNDA:{d},{s}\n", .{ fn_cov.hits, fn_cov.name });
    }
    try out.print("FNF:{d}\n", .{entry.functions_found});
    try out.print("FNH:{d}\n", .{entry.functions_hit});

    for (entry.branches) |branch| {
        const evals = branch.taken +| branch.not_taken;
        try writeBranchEdge(out, branch.line, branch.block_id, 0, branch.taken, evals);
        try writeBranchEdge(out, branch.line, branch.block_id, 1, branch.not_taken, evals);
    }
    try out.print("BRF:{d}\n", .{entry.branches_found});
    try out.print("BRH:{d}\n", .{entry.branches_hit});

    for (entry.lines) |line_cov| {
        try out.print("DA:{d},{d}\n", .{ line_cov.line, line_cov.hits });
    }
    try out.print("LF:{d}\n", .{entry.lines_found});
    try out.print("LH:{d}\n", .{entry.lines_hit});
    try out.writeAll("end_of_record\n");
}

fn writeBranchEdge(
    out: *std.Io.Writer,
    line: u32,
    block_id: u32,
    arm: u32,
    hits: u64,
    total_evals: u64,
) !void {
    if (total_evals == 0) {
        try out.print("BRDA:{d},{d},{d},-\n", .{ line, block_id, arm });
    } else {
        try out.print("BRDA:{d},{d},{d},{d}\n", .{ line, block_id, arm, hits });
    }
}

// --- tests ---

test "lcov emits valid SF, FN, FNDA, BRDA, DA, and end_of_record lines" {
    var fns = [_]mapper.FunctionCoverage{
        .{
            .name = @constCast("main"),
            .start_line = 10,
            .start_pc = 0x0200_0100,
            .hits = 5,
        },
    };
    var lines = [_]mapper.LineCoverage{
        .{ .line = 10, .hits = 5 },
        .{ .line = 12, .hits = 3 },
        .{ .line = 14, .hits = 0 },
    };
    var branches = [_]mapper.BranchCoverage{
        .{ .line = 12, .pc = 0x0200_0108, .block_id = 0, .taken = 2, .not_taken = 1 },
    };
    var files = [_]mapper.FileCoverage{
        .{
            .path = @constCast("src/main.zig"),
            .functions = &fns,
            .lines = &lines,
            .branches = &branches,
            .lines_found = 3,
            .lines_hit = 2,
            .functions_found = 1,
            .functions_hit = 1,
            .branches_found = 2,
            .branches_hit = 2,
        },
    };
    const report: mapper.MappedReport = .{
        .files = &files,
        .totals = .{
            .files = 1,
            .functions_found = 1,
            .functions_hit = 1,
            .lines_found = 3,
            .lines_hit = 2,
            .branches_found = 2,
            .branches_hit = 2,
        },
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, &report, "ra8_unit");

    const expected =
        "TN:ra8_unit\n" ++
        "SF:src/main.zig\n" ++
        "FN:10,main\n" ++
        "FNDA:5,main\n" ++
        "FNF:1\n" ++
        "FNH:1\n" ++
        "BRDA:12,0,0,2\n" ++
        "BRDA:12,0,1,1\n" ++
        "BRF:2\n" ++
        "BRH:2\n" ++
        "DA:10,5\n" ++
        "DA:12,3\n" ++
        "DA:14,0\n" ++
        "LF:3\n" ++
        "LH:2\n" ++
        "end_of_record\n";
    try std.testing.expectEqualStrings(expected, out.written());
}
