//! Standalone memory-writer boundary scanner (RA8EMU-1234 / AM09).
//!
//! Verifies that mutable and raw backing-store reaches inside `src/` stay
//! confined to the H1-H6 hooked writers, barriers, raw/incremental restore,
//! external-backing owners, and snapshot serialization modules, and that
//! `src/chip/core/cpu/memory/` contains no `@constCast` bypasses.
const std = @import("std");

/// Modules allowed to use writer, raw-restore, and backing-slice primitives.
pub const writer_allowlist = [_][]const u8{
    "src/chip/core/cpu/memory/store.zig",
    "src/chip/core/cpu/memory/extra.zig",
    "src/chip/core/cpu/memory/bus.zig",
    "src/chip/core/cpu/bus.zig",
    "src/chip/core/cpu/memory/mapped.zig",
    "src/chip/core/cpu/memory/external_port.zig",
    "src/board/external/backing.zig",
    "src/board/external/memory.zig",
    "src/board/snapshot/memory.zig",
    "src/components/nor_flash/flash.zig",
    "src/components/nor_flash/lines.zig",
    "src/session/history/trail.zig",
    "src/session/history/window_record.zig",
    "src/session/history/window_trail.zig",
    "src/session/history/incremental_restore.zig",
};

/// Modules allowed read-only inspection of `store.pages` (never mutable hooks).
pub const readonly_backing_allowlist = [_][]const u8{
    "src/session/history/shadow_oracle.zig",
};

pub const writer_tokens = [_][]const u8{
    ".locateMut(",
    ".mutRegion(",
    ".touchesMut(",
    ".rawWrite(",
    "rawWriteFn",
};

pub const backing_tokens = [_][]const u8{
    "extra.windows",
    "store.pages",
    "first.pages",
    "memory.pages",
    "s.pages[",
    "?.sdram",
};

/// Canonicalize `path` to forward-slash `src/...` form when under `src/`.
pub fn canonicalSrcPath(path: []const u8, buf: *[512]u8) ?[]const u8 {
    if (path.len > buf.len) return null;
    for (path, 0..) |ch, i| {
        buf[i] = if (ch == '\\') '/' else ch;
    }
    const norm = buf[0..path.len];
    if (std.mem.startsWith(u8, norm, "src/")) return norm;
    var at: usize = 0;
    var best: ?usize = null;
    while (std.mem.indexOfPos(u8, norm, at, "/src/")) |hit| : (at = hit + 1) {
        best = hit + 1;
    }
    return if (best) |idx| norm[idx..] else null;
}

pub fn isWriterAllowed(rel_path: []const u8) bool {
    for (writer_allowlist) |allowed| {
        if (std.mem.eql(u8, rel_path, allowed)) return true;
    }
    return false;
}

pub fn isReadonlyBackingAllowed(rel_path: []const u8) bool {
    for (readonly_backing_allowlist) |allowed| {
        if (std.mem.eql(u8, rel_path, allowed)) return true;
    }
    return false;
}

fn isLineTailCommentOrRawStr(line: []const u8, i: usize) bool {
    if (i + 1 >= line.len) return false;
    const a = line[i];
    const b = line[i + 1];
    return (a == '/' and b == '/') or (a == '\\' and b == '\\');
}

fn skipQuoted(line: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (line[i] == quote) return i;
    }
    return line.len - 1;
}

/// Strip comments, character literals, and string literal payloads from one source line.
fn stripCode(line: []const u8, out: *[2048]u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < out.len) : (i += 1) {
        if (isLineTailCommentOrRawStr(line, i)) break;
        const ch = line[i];
        if (ch == '"' or ch == '\'') {
            i = skipQuoted(line, i, ch);
            out[n] = ch;
            n += 1;
            continue;
        }
        out[n] = ch;
        n += 1;
    }
    return out[0..n];
}

fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

fn isLenAccess(rest: []const u8) bool {
    if (!std.mem.startsWith(u8, rest, ".len")) return false;
    return rest.len == 4 or !isIdentChar(rest[4]);
}

fn hasRawPortSdram(code: []const u8) bool {
    const needle = "port.sdram";
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, needle)) |at| : (from = at + needle.len) {
        if (at > 0 and isIdentChar(code[at - 1])) continue;
        const rest = code[at + needle.len ..];
        if (rest.len > 0 and isIdentChar(rest[0])) continue;
        if (!isLenAccess(rest)) return true;
    }
    return false;
}

/// First unapproved mutable/backing token on `line` for `rel_path`, or null.
pub fn firstViolation(rel_path: []const u8, line: []const u8) ?[]const u8 {
    var code_buf: [2048]u8 = undefined;
    const code = stripCode(line, &code_buf);
    if (code.len == 0) return null;

    if (std.mem.startsWith(u8, rel_path, "src/chip/core/cpu/memory/")) {
        if (std.mem.indexOf(u8, code, "@constCast(") != null) return "@constCast(";
    }

    if (isWriterAllowed(rel_path)) return null;

    for (writer_tokens) |tok| {
        if (std.mem.indexOf(u8, code, tok) != null) return tok;
    }

    if (isReadonlyBackingAllowed(rel_path)) return null;

    for (backing_tokens) |tok| {
        if (std.mem.indexOf(u8, code, tok) != null) return tok;
    }
    if (hasRawPortSdram(code)) return "port.sdram";
    return null;
}

pub fn checkText(rel_path: []const u8, text: []const u8, out: *std.Io.Writer) !usize {
    var findings: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_no: usize = 0;
    while (lines.next()) |line| {
        line_no += 1;
        const tok = firstViolation(rel_path, line) orelse continue;
        findings += 1;
        try out.print("{s}:{d}: unapproved backing access \"{s}\"\n", .{ rel_path, line_no, tok });
    }
    return findings;
}

fn isIgnored(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (part[0] == '.' or std.mem.eql(u8, part, "zig-out") or std.mem.eql(u8, part, "zig-pkg")) return true;
    }
    return false;
}

pub const Summary = struct {
    scanned: usize = 0,
    findings: usize = 0,
};

pub fn scanPath(alloc: std.mem.Allocator, io: std.Io, root: []const u8, out: *std.Io.Writer) !Summary {
    var summary: Summary = .{};
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => {
            try checkFile(alloc, io, root, out, &summary);
            return summary;
        },
        else => return err,
    };
    defer dir.close(io);
    var it = try dir.walk(alloc);
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (isIgnored(entry.path)) continue;
        const full = try std.fs.path.join(alloc, &.{ root, entry.path });
        try checkFile(alloc, io, full, out, &summary);
    }
    return summary;
}

fn checkFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, out: *std.Io.Writer, summary: *Summary) !void {
    var norm_buf: [512]u8 = undefined;
    const rel = canonicalSrcPath(path, &norm_buf) orelse return;
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(8 << 20));
    summary.scanned += 1;
    summary.findings += try checkText(rel, text, out);
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    var buf: [4096]u8 = undefined;
    var err = std.Io.File.stderr().writer(init.io, &buf);
    const out = &err.interface;
    const argv = try init.minimal.args.toSlice(alloc);
    const roots: []const []const u8 = if (argv.len > 1) argv[1..] else &.{"src"};

    var total: Summary = .{};
    for (roots) |root| {
        const one = try scanPath(alloc, init.io, root, out);
        total.scanned += one.scanned;
        total.findings += one.findings;
    }
    if (total.scanned == 0) return error.NothingToCheck;
    if (total.findings > 0) {
        try out.print("memory_writer_guard: {d} violations in {d} files\n", .{ total.findings, total.scanned });
        try out.flush();
        std.process.exit(1);
    }
    try out.print("memory_writer_guard: {d} files clean\n", .{total.scanned});
    try out.flush();
}

test "canonicalSrcPath normalizes relative, nested, and Windows paths" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("src/foo/bar.zig", canonicalSrcPath("src/foo/bar.zig", &buf) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("src/foo/bar.zig", canonicalSrcPath("src\\foo\\bar.zig", &buf) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("src/a.zig", canonicalSrcPath("/tmp/work/src/a.zig", &buf) orelse return error.TestUnexpectedResult);
    try std.testing.expect(canonicalSrcPath("tools/memory_writer_guard.zig", &buf) == null);

    var oversized: [513]u8 = undefined;
    @memset(&oversized, 'a');
    try std.testing.expect(canonicalSrcPath(&oversized, &buf) == null);
}

test "firstViolation catches quote char-literal bypass and raw sdram field prefixes" {
    const rel = "src/chip/periph/demo.zig";
    // Char literal containing '"' must not toggle string mode and hide trailing backing access.
    const hit = firstViolation(rel, "if (ch == '\"') { _ = store.pages[0]; }") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("store.pages", hit);

    // Raw multiline string literal is ignored, while real code is caught.
    try std.testing.expect(firstViolation(rel, "    \\\\store.pages[0]") == null);
    try std.testing.expect(firstViolation(rel, "const n = port.sdram.len;") == null);
    try std.testing.expectEqualStrings("port.sdram", firstViolation(rel, "const n = port.sdram.len_bytes;") orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings("port.sdram", firstViolation(rel, "const x = port.sdram[0];") orelse return error.TestUnexpectedResult);
    try std.testing.expect(firstViolation(rel, "const x = my_port.sdram[0];") == null);
}

test "firstViolation enforces memory constCast and allowlists" {
    const mem_path = "src/chip/core/cpu/memory/store.zig";
    try std.testing.expectEqualStrings("@constCast(", firstViolation(mem_path, "const p = @constCast(q);") orelse return error.TestUnexpectedResult);
    try std.testing.expect(firstViolation(mem_path, "const p = bus.locateMut(0);") == null);

    const ro_path = "src/session/history/shadow_oracle.zig";
    try std.testing.expect(firstViolation(ro_path, "const p = store.pages;") == null);
    try std.testing.expectEqualStrings(".rawWrite(", firstViolation(ro_path, "x.rawWrite(0);") orelse return error.TestUnexpectedResult);
}

test "checkText counts and formats violations" {
    var out_buf: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&out_buf);
    const sample =
        \\const ok = "store.pages";
        \\const bad = store.pages[0];
        \\// .locateMut(0)
        \\const bad2 = x.locateMut(0);
    ;
    const count = try checkText("src/demo.zig", sample, &writer);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "src/demo.zig:2:") != null);
    try std.testing.expect(std.mem.indexOf(u8, writer.buffered(), "src/demo.zig:4:") != null);
}
