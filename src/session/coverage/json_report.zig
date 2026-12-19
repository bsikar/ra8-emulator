//! Structured JSON coverage summary formatter (ADR 0004 D20: pure stream writer).
//!
//! Shared by both `--coverage-json` CLI export and the `coverage.snapshot` RPC.
const std = @import("std");

const mapper = @import("mapper.zig");

pub const schema_version: u32 = 1;

/// Write a structured JSON coverage document matching the `coverage.snapshot` schema.
pub fn write(out: *std.Io.Writer, report: *const mapper.MappedReport) !void {
    const t = report.totals;
    try out.writeAll("{\"schema_version\":1,\"summary\":{");
    try out.print("\"files\":{d},", .{t.files});
    try out.print("\"functions_found\":{d},\"functions_hit\":{d},\"function_pct\":", .{
        t.functions_found,
        t.functions_hit,
    });
    try writePercent(out, t.functions_hit, t.functions_found);
    try out.print(",\"lines_found\":{d},\"lines_hit\":{d},\"line_pct\":", .{
        t.lines_found,
        t.lines_hit,
    });
    try writePercent(out, t.lines_hit, t.lines_found);
    try out.print(",\"branches_found\":{d},\"branches_hit\":{d},\"branch_pct\":", .{
        t.branches_found,
        t.branches_hit,
    });
    try writePercent(out, t.branches_hit, t.branches_found);
    try out.print(
        ",\"mcdc_decisions_total\":{d},\"mcdc_decisions_covered\":{d}," ++
            "\"mcdc_conditions_total\":{d},\"mcdc_conditions_covered\":{d},\"mcdc_pct\":",
        .{
            t.mcdc_decisions_total,
            t.mcdc_decisions_covered,
            t.mcdc_conditions_total,
            t.mcdc_conditions_covered,
        },
    );
    try writePercent(out, t.mcdc_conditions_covered, t.mcdc_conditions_total);
    try out.print(",\"unmapped_blocks\":{d},\"unmapped_branches\":{d}", .{
        report.unmapped_blocks,
        report.unmapped_branches,
    });
    try out.writeAll("},\"files\":[");
    for (report.files, 0..) |entry, idx| {
        if (idx != 0) try out.writeByte(',');
        try writeFileRow(out, entry);
    }
    try out.writeAll("]}");
}

fn writeFileRow(out: *std.Io.Writer, entry: mapper.FileCoverage) !void {
    try out.writeAll("{\"path\":");
    try writeJsonString(out, entry.path);
    try out.print(
        ",\"functions_found\":{d},\"functions_hit\":{d}," ++
            "\"lines_found\":{d},\"lines_hit\":{d}," ++
            "\"branches_found\":{d},\"branches_hit\":{d},\"functions\":[",
        .{
            entry.functions_found,
            entry.functions_hit,
            entry.lines_found,
            entry.lines_hit,
            entry.branches_found,
            entry.branches_hit,
        },
    );
    for (entry.functions, 0..) |fn_cov, idx| {
        if (idx != 0) try out.writeByte(',');
        try out.writeAll("{\"name\":");
        try writeJsonString(out, fn_cov.name);
        try out.print(",\"start_line\":{d},\"start_pc\":{d},\"hits\":{d}}}", .{
            fn_cov.start_line,
            fn_cov.start_pc,
            fn_cov.hits,
        });
    }
    try out.writeAll("],\"lines\":[");
    for (entry.lines, 0..) |line_cov, idx| {
        if (idx != 0) try out.writeByte(',');
        try out.print("{{\"line\":{d},\"hits\":{d}}}", .{ line_cov.line, line_cov.hits });
    }
    try out.writeAll("],\"branches\":[");
    for (entry.branches, 0..) |br, idx| {
        if (idx != 0) try out.writeByte(',');
        try out.print(
            "{{\"line\":{d},\"pc\":{d},\"block_id\":{d},\"taken\":{d},\"not_taken\":{d}}}",
            .{ br.line, br.pc, br.block_id, br.taken, br.not_taken },
        );
    }
    try out.writeAll("]}");
}

/// Write a fixed-point percentage `XX.YY` with two decimal digits.
pub fn writePercent(out: *std.Io.Writer, hit: u32, found: u32) !void {
    const hundredths = mapper.percentHundredths(hit, found);
    try out.print("{d}.{d:0>2}", .{ hundredths / 100, hundredths % 100 });
}

/// Write a valid RFC 8259 JSON string literal.
pub fn writeJsonString(out: *std.Io.Writer, text: []const u8) !void {
    try out.writeByte('"');
    for (text) |ch| {
        switch (ch) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            '\t' => try out.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try out.print("\\u{X:0>4}", .{ch});
                } else {
                    try out.writeByte(ch);
                }
            },
        }
    }
    try out.writeByte('"');
}

// --- tests ---

test "json_report emits valid parseable JSON with exact summary and file rows" {
    var fns = [_]mapper.FunctionCoverage{
        .{
            .name = @constCast("tick"),
            .start_line = 20,
            .start_pc = 0x0200_0400,
            .hits = 4,
        },
    };
    var lines = [_]mapper.LineCoverage{
        .{ .line = 20, .hits = 4 },
        .{ .line = 21, .hits = 0 },
    };
    var branches = [_]mapper.BranchCoverage{
        .{ .line = 21, .pc = 0x0200_0408, .block_id = 0, .taken = 3, .not_taken = 0 },
    };
    var files = [_]mapper.FileCoverage{
        .{
            .path = @constCast("src/app/\"quoted\"\\main.zig"),
            .functions = &fns,
            .lines = &lines,
            .branches = &branches,
            .lines_found = 2,
            .lines_hit = 1,
            .functions_found = 1,
            .functions_hit = 1,
            .branches_found = 2,
            .branches_hit = 1,
        },
    };
    const report: mapper.MappedReport = .{
        .files = &files,
        .totals = .{
            .files = 1,
            .functions_found = 1,
            .functions_hit = 1,
            .lines_found = 2,
            .lines_hit = 1,
            .branches_found = 2,
            .branches_hit = 1,
            .mcdc_decisions_total = 1,
            .mcdc_decisions_covered = 1,
            .mcdc_conditions_total = 2,
            .mcdc_conditions_covered = 2,
        },
    };

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, &report);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer parsed.deinit();

    const root_obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1), root_obj.get("schema_version").?.integer);
    const summary = root_obj.get("summary").?.object;
    try std.testing.expectEqual(@as(i64, 1), summary.get("files").?.integer);
    try std.testing.expectEqual(@as(i64, 2), summary.get("lines_found").?.integer);
    try std.testing.expectEqual(@as(i64, 1), summary.get("lines_hit").?.integer);
    try std.testing.expectEqual(@as(f64, 50.0), summary.get("line_pct").?.float);
    try std.testing.expectEqual(@as(f64, 100.0), summary.get("mcdc_pct").?.float);

    const file_rows = root_obj.get("files").?.array;
    try std.testing.expectEqual(@as(usize, 1), file_rows.items.len);
    try std.testing.expectEqualStrings(
        "src/app/\"quoted\"\\main.zig",
        file_rows.items[0].object.get("path").?.string,
    );
}
