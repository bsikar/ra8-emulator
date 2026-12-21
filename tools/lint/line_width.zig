//! Source columns are checked separately from function size and complexity.
const std = @import("std");

const zlinter = @import("zlinter");

pub const Config = struct {
    severity: zlinter.rules.LintProblemSeverity = .warning,
    max_columns: usize = 120,
};

pub fn buildRule(_: zlinter.rules.RuleOptions) zlinter.rules.LintRule {
    return .{ .rule_id = "line_width", .run = &run };
}

fn stepQuote(c: u8, in_str: *bool, escaped: *bool) bool {
    if (!in_str.*) return false;
    if (escaped.*) {
        escaped.* = false;
    } else if (c == '\\') {
        escaped.* = true;
    } else if (c == '"') {
        in_str.* = false;
    }
    return true;
}

fn isTopLevelTestStart(line: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, line, " \r");
    if (!std.mem.startsWith(u8, trimmed, "test ") and !std.mem.startsWith(u8, trimmed, "test{")) return false;
    var in_str = false;
    var escaped = false;
    var i: usize = 4;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (stepQuote(c, &in_str, &escaped)) continue;
        if (c == '/' and i + 1 < trimmed.len and trimmed[i + 1] == '/') break;
        if (c == '"') {
            in_str = true;
        } else if (c == '{') {
            return true;
        }
    }
    return false;
}

fn run(
    rule: zlinter.rules.LintRule,
    session: *zlinter.session.LintSession,
    doc: *const zlinter.session.LintDocument,
    options: zlinter.rules.RunOptions,
) zlinter.rules.RunError!?zlinter.results.LintResult {
    const config = options.getConfig(Config);
    if (config.severity == .off) return null;

    const allocator = session.runtime.sessionArena();
    var problems: std.ArrayList(zlinter.results.LintProblem) = .empty;
    var lines = std.mem.splitScalar(u8, doc.source(session), '\n');
    var offset: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (isTopLevelTestStart(line)) break;
        const columns = std.unicode.utf8CountCodepoints(line) catch line.len;
        if (columns > config.max_columns) {
            try problems.append(allocator, .{
                .rule_id = rule.rule_id,
                .severity = config.severity,
                .start = .{ .byte_offset = offset },
                .end = .{ .byte_offset = offset + line.len - 1 },
                .message = try std.fmt.allocPrint(allocator, "Line has {d} columns; limit is {d}.", .{
                    columns, config.max_columns,
                }),
            });
        }
        offset += raw.len + 1;
    }

    if (problems.items.len == 0) return null;
    return try zlinter.results.LintResult.init(doc.file_id, try problems.toOwnedSlice(allocator));
}
