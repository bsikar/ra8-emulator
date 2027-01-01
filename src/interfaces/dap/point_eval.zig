//! Conditional, hit-count, and logpoint evaluation for DAP breakpoints (RA8EMU-1708).
const std = @import("std");

const session = @import("ra8_session");

pub const HitOp = enum { eq, ge, mod };

pub const HitCond = struct {
    op: HitOp,
    target: u32,

    pub fn parse(raw: []const u8) ?HitCond {
        const s = std.mem.trim(u8, raw, " \t");
        if (s.len == 0) return null;
        if (std.mem.startsWith(u8, s, ">=")) {
            const n = std.fmt.parseInt(u32, std.mem.trim(u8, s[2..], " \t"), 0) catch return null;
            return .{ .op = .ge, .target = n };
        }
        if (std.mem.startsWith(u8, s, "==")) {
            const n = std.fmt.parseInt(u32, std.mem.trim(u8, s[2..], " \t"), 0) catch return null;
            return .{ .op = .eq, .target = n };
        }
        if (s[0] == '%') {
            const n = std.fmt.parseInt(u32, std.mem.trim(u8, s[1..], " \t"), 0) catch return null;
            if (n == 0) return null;
            return .{ .op = .mod, .target = n };
        }
        const n = std.fmt.parseInt(u32, s, 0) catch return null;
        return .{ .op = .ge, .target = n };
    }

    pub fn matches(self: HitCond, hits: u32) bool {
        return switch (self.op) {
            .eq => hits == self.target,
            .ge => hits >= self.target,
            .mod => (hits % self.target) == 0,
        };
    }
};

/// Check whether `expr` is a valid register/integer condition expression.
pub fn isValidCondition(expr: []const u8) bool {
    const trimmed = std.mem.trim(u8, expr, " \t");
    if (trimmed.len == 0) return false;
    const ops = [_][]const u8{ "==", "!=", "<=", ">=", "<", ">", "&" };
    for (ops) |op| {
        if (std.mem.indexOf(u8, trimmed, op)) |pos| {
            return isValidAtom(trimmed[0..pos]) and isValidAtom(trimmed[pos + op.len ..]);
        }
    }
    return isValidAtom(trimmed);
}

fn isValidAtom(raw: []const u8) bool {
    const s = std.mem.trim(u8, raw, " \t$");
    if (s.len == 0) return false;
    const parsed: ?u32 = std.fmt.parseInt(u32, s, 0) catch null;
    if (parsed != null) return true;
    var lower_buf: [16]u8 = undefined;
    if (s.len > lower_buf.len) return false;
    const lower = std.ascii.lowerString(&lower_buf, s);
    return std.meta.stringToEnum(session.api.Register, lower) != null;
}

/// Evaluate a simple register/value condition like `r0 == 1`, `pc != 0x100`, `r1 >= r2`, `r0 & 4`.
pub fn evalCondition(live: *session.api.Session, core: session.api.Core, expr: []const u8) bool {
    const trimmed = std.mem.trim(u8, expr, " \t");
    if (trimmed.len == 0) return true;
    const ops = [_][]const u8{ "==", "!=", "<=", ">=", "<", ">", "&" };
    for (ops) |op| {
        if (std.mem.indexOf(u8, trimmed, op)) |pos| {
            const lhs = resolveAtom(live, core, trimmed[0..pos]) orelse return false;
            const rhs = resolveAtom(live, core, trimmed[pos + op.len ..]) orelse return false;
            return compare(op, lhs, rhs);
        }
    }
    const solo = resolveAtom(live, core, trimmed) orelse return false;
    return solo != 0;
}

/// Format a logMessage, expanding `{reg}` placeholders such as `{r0}` or `{pc}` in hex.
pub fn formatLogMessage(
    live: *session.api.Session,
    core: session.api.Core,
    template: []const u8,
    buf: []u8,
) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var i: usize = 0;
    while (i < template.len) {
        i = writeLogStep(&w, live, core, template, i) orelse break;
    }
    w.writeByte('\n') catch return buf[0..w.end];
    return buf[0..w.end];
}

fn writeLogStep(
    w: *std.Io.Writer,
    live: *session.api.Session,
    core: session.api.Core,
    template: []const u8,
    i: usize,
) ?usize {
    if (template[i] == '{') {
        if (std.mem.indexOfScalarPos(u8, template, i + 1, '}')) |close| {
            writePlaceholder(w, live, core, template[i .. close + 1]) catch return null;
            return close + 1;
        }
    }
    w.writeByte(template[i]) catch return null;
    return i + 1;
}

fn writePlaceholder(
    w: *std.Io.Writer,
    live: *session.api.Session,
    core: session.api.Core,
    token: []const u8,
) !void {
    const name = token[1 .. token.len - 1];
    if (resolveAtom(live, core, name)) |val| {
        try w.print("0x{X:0>8}", .{val});
    } else {
        try w.writeAll(token);
    }
}

fn resolveAtom(live: *session.api.Session, core: session.api.Core, raw: []const u8) ?u32 {
    const s = std.mem.trim(u8, raw, " \t$");
    if (s.len == 0) return null;
    const parsed: ?u32 = std.fmt.parseInt(u32, s, 0) catch null;
    if (parsed) |num| return num;
    var lower_buf: [16]u8 = undefined;
    if (s.len <= lower_buf.len) {
        const lower = std.ascii.lowerString(&lower_buf, s);
        if (std.meta.stringToEnum(session.api.Register, lower)) |reg| {
            return live.register(core, reg) catch null;
        }
    }
    return null;
}

fn compare(op: []const u8, lhs: u32, rhs: u32) bool {
    if (std.mem.eql(u8, op, "==")) return lhs == rhs;
    if (std.mem.eql(u8, op, "!=")) return lhs != rhs;
    if (std.mem.eql(u8, op, "<=")) return lhs <= rhs;
    if (std.mem.eql(u8, op, ">=")) return lhs >= rhs;
    if (std.mem.eql(u8, op, "<")) return lhs < rhs;
    if (std.mem.eql(u8, op, ">")) return lhs > rhs;
    if (std.mem.eql(u8, op, "&")) return (lhs & rhs) != 0;
    return false;
}

test "HitCond parses exact, >=, and modulo hit counts" {
    const ge = HitCond.parse("3").?;
    try std.testing.expect(!ge.matches(2));
    try std.testing.expect(ge.matches(3));
    const eq = HitCond.parse("==2").?;
    try std.testing.expect(!eq.matches(1));
    try std.testing.expect(eq.matches(2));
    try std.testing.expect(!eq.matches(3));
    const mod = HitCond.parse("%4").?;
    try std.testing.expect(!mod.matches(3));
    try std.testing.expect(mod.matches(4));
    try std.testing.expect(HitCond.parse("%0") == null);
    try std.testing.expect(HitCond.parse("bad") == null);
}
