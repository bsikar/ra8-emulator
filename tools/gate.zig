//! The light build gate: file and function length checks.
//!
//! AGENTS.md asks for short files and short functions, and for the gate that
//! enforces it to stay light. This is the whole of it: count the lines in
//! every .zig file under the given paths, count the lines in every function
//! declared at the top level of a file or of a container, and report anything
//! over the limit. `zig fmt --check` is the other half and lives in build.zig,
//! where the build system already knows how to run it.
//!
//! The scan leans on the formatter: in zig-fmt'd source a function's closing
//! brace sits at the same column as the `fn` that opened it, so finding the
//! end of a function is a column comparison rather than a parse.
const std = @import("std");

/// The limits AGENTS.md promises. Both are overridable from the command line
/// so a one-off audit can ask a different question without a rebuild.
pub const limits = struct {
    pub const file_lines: usize = 400;
    pub const fn_lines: usize = 80;
};

pub const Function = struct {
    name: []const u8,
    start_line: usize,
    lines: usize,
};

/// Lines in `text`, counting a trailing newline as the end of its line and
/// not as the start of another.
pub fn countLines(text: []const u8) usize {
    if (text.len == 0) return 0;
    const breaks = std.mem.count(u8, text, "\n");
    return if (text[text.len - 1] == '\n') breaks else breaks + 1;
}

const TestLine = enum { none, single, open };
const test_divider = "// --- tests ---";

fn isTestDivider(line: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), test_divider);
}

fn isBlankLine(line: []const u8) bool {
    return std.mem.trim(u8, line, " \t\r").len == 0;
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

const BraceScan = struct {
    in_str: bool = false,
    escaped: bool = false,
    depth: isize = 0,
    saw_open: bool = false,

    fn step(self: *BraceScan, c: u8) void {
        if (stepQuote(c, &self.in_str, &self.escaped)) return;
        if (c == '"') {
            self.in_str = true;
        } else if (c == '{') {
            self.saw_open = true;
            self.depth += 1;
        } else if (c == '}' and self.saw_open) {
            self.depth -= 1;
        }
    }
};

fn isTestPrefix(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "test ") or std.mem.startsWith(u8, line, "test{");
}

fn classifyTopLevelTest(line: []const u8) TestLine {
    const trimmed = std.mem.trimEnd(u8, line, " \r");
    if (!isTestPrefix(trimmed)) return .none;
    var scan: BraceScan = .{};
    var i: usize = 4;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (!scan.in_str and c == '/' and i + 1 < trimmed.len and trimmed[i + 1] == '/') break;
        scan.step(c);
    }
    if (!scan.saw_open) return .none;
    return if (scan.depth == 0) .single else .open;
}

/// Returns the 1-based line number of the first top-level `pub ` declaration
/// placed below `// --- tests ---`, or null when everything below is private.
pub fn pubAfterTestDivider(text: []const u8) ?usize {
    var pos: usize = 0;
    var line_no: usize = 0;
    var past_divider = false;
    while (pos < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..end];
        pos = if (end < text.len) end + 1 else text.len;
        line_no += 1;
        if (!past_divider) {
            past_divider = isTestDivider(line);
            continue;
        }
        if (std.mem.startsWith(u8, line, "pub ")) return line_no;
    }
    return null;
}

/// Production lines in `text`: excludes top-level `test` blocks, blank lines
/// separating them, and private test-only helpers below `// --- tests ---`.
const ProdCounter = struct {
    total: usize = 0,
    pending_blanks: usize = 0,
    in_test: bool = false,
    saw_test: bool = false,

    fn feed(self: *ProdCounter, line: []const u8) bool {
        if (self.in_test) {
            if (line.len > 0 and line[0] == '}') self.in_test = false;
            return true;
        }
        if (isTestDivider(line)) return false;
        switch (classifyTopLevelTest(line)) {
            .open => {
                self.in_test = true;
                self.saw_test = true;
                self.pending_blanks = 0;
            },
            .single => {
                self.saw_test = true;
                self.pending_blanks = 0;
            },
            .none => self.countNonTest(line),
        }
        return true;
    }

    fn countNonTest(self: *ProdCounter, line: []const u8) void {
        if (self.saw_test and isBlankLine(line)) {
            self.pending_blanks += 1;
            return;
        }
        self.total += self.pending_blanks + 1;
        self.pending_blanks = 0;
    }
};

pub fn countProductionLines(text: []const u8) usize {
    var counter: ProdCounter = .{};
    var pos: usize = 0;
    while (pos < text.len) {
        const end = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..end];
        pos = if (end < text.len) end + 1 else text.len;
        if (!counter.feed(line)) break;
    }
    return counter.total;
}

/// Walks the function declarations of one source file in order. Functions
/// nested inside another function are not reported separately; their lines
/// count towards the function that holds them.
pub const Scanner = struct {
    text: []const u8,
    pos: usize = 0,
    line_no: usize = 0,

    pub fn init(text: []const u8) Scanner {
        return .{ .text = text };
    }

    pub fn next(self: *Scanner) ?Function {
        while (self.nextLine()) |line| {
            const indent = indentOf(line);
            const name = declaredName(line[indent..]) orelse continue;
            const start = self.line_no;
            return .{ .name = name, .start_line = start, .lines = self.spanToClose(indent, start) };
        }
        return null;
    }

    fn nextLine(self: *Scanner) ?[]const u8 {
        if (self.pos >= self.text.len) return null;
        const end = std.mem.indexOfScalarPos(u8, self.text, self.pos, '\n') orelse self.text.len;
        const line = self.text[self.pos..end];
        self.pos = if (end < self.text.len) end + 1 else self.text.len;
        self.line_no += 1;
        return line;
    }

    /// Lines from the declaration through the brace that closes it. An
    /// unterminated function counts to the end of the file rather than
    /// swallowing the ones that follow it.
    fn spanToClose(self: *Scanner, indent: usize, start: usize) usize {
        while (self.nextLine()) |line| {
            if (indentOf(line) != indent) continue;
            const rest = line[indent..];
            if (rest.len > 0 and rest[0] == '}') return self.line_no - start + 1;
        }
        return self.line_no - start + 1;
    }
};

fn indentOf(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') {
        i += 1;
    }
    return i;
}

/// The name of the function `line` declares, or null when it declares none.
/// A prototype with no body (`extern fn`, a `fn` type) ends in `;` and is not
/// one.
pub fn declaredName(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, line, " \r");
    if (std.mem.endsWith(u8, trimmed, ";")) return null;

    var words = std.mem.tokenizeScalar(u8, trimmed, ' ');
    var seen: usize = 0;
    while (words.next()) |word| : (seen += 1) {
        if (std.mem.eql(u8, word, "fn")) break;
        if (seen >= 3) return null;
        const qualifier = std.mem.eql(u8, word, "pub") or std.mem.eql(u8, word, "inline") or
            std.mem.eql(u8, word, "noinline") or std.mem.eql(u8, word, "export") or
            std.mem.eql(u8, word, "threadlocal");
        if (!qualifier) return null;
    } else {
        return null;
    }

    const after = words.rest();
    const open = std.mem.indexOfScalar(u8, after, '(') orelse return null;
    const name = std.mem.trim(u8, after[0..open], " ");
    return if (name.len == 0) null else name;
}

/// gate [--max-file N] [--max-fn N] <path>...
///
/// A path is a .zig file or a directory to walk. Every violation is printed;
/// the exit status is 1 when there was at least one.
pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(alloc);
    var buf: [4096]u8 = undefined;
    var err = std.Io.File.stderr().writer(init.io, &buf);
    var run: Run = .{ .alloc = alloc, .io = init.io, .out = &err.interface };
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--max-file") or std.mem.eql(u8, arg, "--max-fn")) {
            i += 1;
            if (i == argv.len) return error.MissingValue;
            const value = try std.fmt.parseInt(usize, argv[i], 10);
            if (arg[6] == 'f' and arg.len == 10) run.max_file = value else run.max_fn = value;
        } else {
            try run.walk(arg);
        }
    }
    if (run.scanned == 0) return error.NothingToCheck;
    try run.report();
    try run.out.flush();
    if (run.findings > 0) std.process.exit(1);
}

/// A directory the build fills in (caches, outputs, fetched packages) rather
/// than one the repository owns.
fn isFetched(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (part[0] == '.' or
            std.mem.eql(u8, part, "zig-out") or
            std.mem.eql(u8, part, "zig-pkg") or
            std.mem.eql(u8, part, "node_modules") or
            std.mem.eql(u8, part, "dist")) return true;
    }
    return false;
}

/// One invocation: the limits it is holding files to and what it has seen.
const Run = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    max_file: usize = limits.file_lines,
    max_fn: usize = limits.fn_lines,
    scanned: usize = 0,
    findings: usize = 0,
    worst_file: usize = 0,
    worst_fn: usize = 0,

    fn walk(self: *Run, path: []const u8) !void {
        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => return self.check(path),
            else => return err,
        };
        defer dir.close(self.io);

        var it = try dir.walk(self.alloc);
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
            if (isFetched(entry.path)) continue;
            const full = try std.fs.path.join(self.alloc, &.{ path, entry.path });
            try self.check(full);
        }
    }

    fn check(self: *Run, path: []const u8) !void {
        const text = try std.Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(4 << 20));
        self.scanned += 1;

        if (pubAfterTestDivider(text)) |pub_line| {
            self.findings += 1;
            try self.out.print("{s}:{d}: pub declaration is not allowed below // --- tests ---\n", .{ path, pub_line });
        }

        const file_lines = countProductionLines(text);
        self.worst_file = @max(self.worst_file, file_lines);
        if (file_lines > self.max_file) try self.flag(path, 0, "the file", file_lines, self.max_file);

        var scanner = Scanner.init(text);
        while (scanner.next()) |func| {
            self.worst_fn = @max(self.worst_fn, func.lines);
            if (func.lines > self.max_fn) try self.flag(path, func.start_line, func.name, func.lines, self.max_fn);
        }
    }

    fn flag(self: *Run, path: []const u8, line: usize, what: []const u8, lines: usize, max: usize) !void {
        self.findings += 1;
        if (line == 0) {
            try self.out.print("{s}: {s} is {d} lines, over the {d}-line limit\n", .{ path, what, lines, max });
        } else {
            try self.out.print(
                "{s}:{d}: {s} is {d} lines, over the {d}-line limit\n",
                .{ path, line, what, lines, max },
            );
        }
    }

    fn report(self: *Run) !void {
        if (self.findings > 0) {
            try self.out.print("gate: {d} over the limit in {d} files\n", .{ self.findings, self.scanned });
            return;
        }
        try self.out.print(
            "gate: {d} files, longest {d} lines (limit {d}), longest function {d} lines (limit {d})\n",
            .{ self.scanned, self.worst_file, self.max_file, self.worst_fn, self.max_fn },
        );
    }
};
