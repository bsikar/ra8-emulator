//! Which encodings have conformance vectors. A semantics module claims the
//! encodings it implements and lists the encoding of every vector it carries;
//! an encoding claimed with no vector is a gap, and the suite test turns a gap
//! into a failed `zig build test`.
const std = @import("std");

/// How many of `covered` name `encoding`.
pub fn count(encoding: []const u8, covered: []const []const u8) usize {
    var n: usize = 0;
    for (covered) |name| {
        if (std.mem.eql(u8, name, encoding)) n += 1;
    }
    return n;
}

/// The first claimed encoding that no vector covers, or null when every
/// claimed encoding has at least one.
pub fn firstMissing(claimed: []const []const u8, covered: []const []const u8) ?[]const u8 {
    for (claimed) |encoding| {
        if (count(encoding, covered) == 0) return encoding;
    }
    return null;
}

/// The first vector encoding that nothing claims, or null. A vector for an
/// encoding nobody claims is a typo in its name or a claim someone forgot.
pub fn firstUnclaimed(claimed: []const []const u8, covered: []const []const u8) ?[]const u8 {
    for (covered) |encoding| {
        if (count(encoding, claimed) == 0) return encoding;
    }
    return null;
}

/// The coverage table as Markdown: one row per claimed encoding, in claim
/// order, with its vector count and "missing" where the count is zero.
pub fn writeTable(writer: anytype, claimed: []const []const u8, covered: []const []const u8) !void {
    try writer.writeAll("| Encoding | Vectors |\n|---|---|\n");
    for (claimed) |encoding| {
        const n = count(encoding, covered);
        if (n == 0) {
            try writer.print("| {s} | missing |\n", .{encoding});
        } else {
            try writer.print("| {s} | {d} |\n", .{ encoding, n });
        }
    }
}

/// The whole coverage document, tests/chip/core/cpu/conformance/coverage.md: a short header saying
/// what the table is and how to regenerate it, then the table.
pub fn writeDocument(writer: anytype, claimed: []const []const u8, covered: []const []const u8) !void {
    try writer.writeAll(
        \\# Conformance coverage
        \\
        \\Every encoding the Zig core's semantics claim, and how many vectors from
        \\the Arm ARM (DDI0553) pseudocode cover it. Generated from
        \\tests/chip/core/cpu/conformance/suite.zig; `zig build test` fails when this file
        \\is stale or a semantics encoding is missing. Regenerate with
        \\`RA8_BLESS_CONFORMANCE=1 zig build test`.
        \\
        \\
    );
    if (claimed.len == 0) {
        try writer.writeAll("No encodings claimed yet.\n");
        return;
    }
    try writeTable(writer, claimed, covered);
}

/// The decode-table section: one row per group the Zig decode table
/// registers, in decode order, with how many vectors name the group. A group
/// with none reads "missing", and the suite test fails the build on it as it
/// does for a semantics encoding (RA8EMU-278).
pub fn writeDecoded(writer: anytype, decoded: []const []const u8, covered: []const []const u8) !void {
    try writer.writeAll(
        \\
        \\## Decode table
        \\
        \\Every instruction group the Zig decode table registers
        \\(src/chip/core/cpu/ops/table.zig), and how many conformance vectors name it.
        \\The FP and MVE groups' semantics are covered encoding by encoding in the
        \\table above. A group with no vector fails `zig build test`.
        \\
        \\
    );
    try writer.writeAll("| Group | Vectors |\n|---|---|\n");
    for (decoded) |group| {
        const n = count(group, covered);
        if (n == 0) {
            try writer.print("| {s} | missing |\n", .{group});
        } else {
            try writer.print("| {s} | {d} |\n", .{ group, n });
        }
    }
}

test "count is how many vectors name the encoding" {
    try std.testing.expectEqual(@as(usize, 2), coverage.count("VADD (floating-point)", &test_covered));
    try std.testing.expectEqual(@as(usize, 0), coverage.count("VSUB (floating-point)", &test_covered));
}

test "the first claimed encoding with no vector is the gap" {
    try std.testing.expectEqualStrings("VSUB (floating-point)", coverage.firstMissing(&test_claimed, &test_covered).?);
    try std.testing.expectEqual(@as(?[]const u8, null), coverage.firstMissing(&test_claimed, &test_claimed));
}

test "a vector for an encoding nobody claims is caught" {
    const typo = [_][]const u8{ "VADD (floating-point)", "VADD.F23 T1" };
    try std.testing.expectEqualStrings("VADD.F23 T1", coverage.firstUnclaimed(&test_claimed, &typo).?);
    try std.testing.expectEqual(@as(?[]const u8, null), coverage.firstUnclaimed(&test_claimed, &test_covered));
}

test "the table lists every claim in order and marks the gap" {
    var buf: [256]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try coverage.writeTable(&stream, &test_claimed, &test_covered);
    try std.testing.expectEqualStrings(
        "| Encoding | Vectors |\n|---|---|\n" ++
            "| VADD (floating-point) | 2 |\n| VSUB (floating-point) | missing |\n| VMUL (floating-point) | 1 |\n",
        stream.buffered(),
    );
}

test "the document says so when nothing is claimed yet" {
    var buf: [1024]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try coverage.writeDocument(&stream, &.{}, &.{});
    try std.testing.expect(std.mem.startsWith(u8, stream.buffered(), "# Conformance coverage\n"));
    try std.testing.expect(std.mem.endsWith(u8, stream.buffered(), "No encodings claimed yet.\n"));
}

test "the document ends with the table once something is test_claimed" {
    var buf: [1024]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buf);
    try coverage.writeDocument(&stream, &test_claimed, &test_covered);
    try std.testing.expect(std.mem.endsWith(u8, stream.buffered(), "| VMUL (floating-point) | 1 |\n"));
}

const coverage = @This();
const ra8 = @import("ra8");
const test_claimed = [_][]const u8{ "VADD (floating-point)", "VSUB (floating-point)", "VMUL (floating-point)" };
const test_covered = [_][]const u8{ "VADD (floating-point)", "VADD (floating-point)", "VMUL (floating-point)" };
