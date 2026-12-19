//! DO-178C Level B / IEC 61508 SIL 3 MC/DC verification report JSON formatter.
//!
//! Emits auditable Software Verification Results (`SVR`) JSON including every
//! tracked decision, per-condition true/false observations, and concrete
//! unique-cause independence pairs (ADR 0004 D20: pure stream writer).
const std = @import("std");

const cpu_coverage = @import("ra8_chip").core.cpu.coverage;
const json_report = @import("json_report.zig");

pub const standard_label = "DO-178C Level B / IEC 61508 SIL 3";
pub const criterion_label = "MC/DC (Unique-Cause Independence Pairs)";

/// Write an MC/DC verification report from a default `McdcTracker`.
pub fn write(out: *std.Io.Writer, tracker: *const cpu_coverage.McdcTracker) !void {
    var decisions_buf: [cpu_coverage.McdcTracker.capacity]cpu_coverage.mcdc.DecisionStatus = undefined;
    const decisions = tracker.snapshotDecisions(&decisions_buf);
    try writeFromSnapshot(out, tracker.summary(), decisions);
}

/// Write an MC/DC verification report from an already-collected summary and decision list.
pub fn writeFromSnapshot(
    out: *std.Io.Writer,
    summary: cpu_coverage.mcdc.Summary,
    decisions: []const cpu_coverage.mcdc.DecisionStatus,
) !void {
    try out.writeAll("{\"schema_version\":1,\"standard\":");
    try json_report.writeJsonString(out, standard_label);
    try out.writeAll(",\"criterion\":");
    try json_report.writeJsonString(out, criterion_label);
    try out.print(",\"passed\":{},\"summary\":{{", .{summary.passed()});
    try out.print(
        "\"decisions_total\":{d},\"decisions_covered\":{d}," ++
            "\"conditions_total\":{d},\"conditions_covered\":{d},\"mcdc_pct\":",
        .{
            summary.decisions_total,
            summary.decisions_covered,
            summary.conditions_total,
            summary.conditions_covered,
        },
    );
    try json_report.writePercent(out, summary.conditions_covered, summary.conditions_total);
    try out.print(
        ",\"total_evaluations\":{d},\"overflow_decisions\":{d},\"overflow_observations\":{d}",
        .{
            summary.total_evaluations,
            summary.overflow_decisions,
            summary.overflow_observations,
        },
    );
    try out.writeAll("},\"decisions\":[");
    for (decisions, 0..) |status, idx| {
        if (idx != 0) try out.writeByte(',');
        try writeDecision(out, status);
    }
    try out.writeAll("]}");
}

fn writeDecision(out: *std.Io.Writer, status: cpu_coverage.mcdc.DecisionStatus) !void {
    try out.print(
        "{{\"decision_id\":{d},\"condition_count\":{d},\"evaluations\":{d}," ++
            "\"true_hits\":{d},\"false_hits\":{d},\"decision_covered\":{}," ++
            "\"mcdc_covered\":{},\"conditions\":[",
        .{
            status.decision_id,
            status.cond_count,
            status.evaluations,
            status.true_hits,
            status.false_hits,
            status.decision_covered,
            status.mcdc_covered,
        },
    );
    for (status.conditionSlice(), 0..) |cond, idx| {
        if (idx != 0) try out.writeByte(',');
        try writeCondition(out, cond);
    }
    try out.writeAll("]}");
}

fn writeCondition(out: *std.Io.Writer, cond: cpu_coverage.mcdc.ConditionStatus) !void {
    try out.print(
        "{{\"index\":{d},\"true_seen\":{},\"false_seen\":{}," ++
            "\"independently_covered\":{},\"independence_pair\":",
        .{
            cond.index,
            cond.true_seen,
            cond.false_seen,
            cond.independently_covered,
        },
    );
    if (cond.pair) |pair| {
        try out.print("{{\"true_mask\":{d},\"false_mask\":{d}}}}}", .{ pair.true_mask, pair.false_mask });
    } else {
        try out.writeAll("null}");
    }
}

// --- tests ---

test "mcdc_report emits valid SVR JSON for full and partial MC/DC" {
    var tracker: cpu_coverage.McdcTracker = .{};
    tracker.enable();
    tracker.recordConditionOutcome(1, 2, 0b11, true);
    tracker.recordConditionOutcome(1, 2, 0b10, false);
    tracker.recordConditionOutcome(1, 2, 0b01, false);

    var pass_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer pass_out.deinit();
    try write(&pass_out.writer, &tracker);

    const pass_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, pass_out.written(), .{});
    defer pass_parsed.deinit();
    try std.testing.expect(pass_parsed.value.object.get("passed").?.bool);
    try std.testing.expectEqualStrings(standard_label, pass_parsed.value.object.get("standard").?.string);

    tracker.recordConditionOutcome(2, 2, 0b11, true);
    tracker.recordConditionOutcome(2, 2, 0b00, false);

    var fail_out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer fail_out.deinit();
    try write(&fail_out.writer, &tracker);

    const fail_parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, fail_out.written(), .{});
    defer fail_parsed.deinit();
    try std.testing.expect(!fail_parsed.value.object.get("passed").?.bool);
    const decisions = fail_parsed.value.object.get("decisions").?.array;
    try std.testing.expectEqual(@as(usize, 2), decisions.items.len);
    const d2 = decisions.items[1].object;
    try std.testing.expect(!d2.get("mcdc_covered").?.bool);
    try std.testing.expect(d2.get("conditions").?.array.items[0].object.get("independence_pair").? == .null);
}
