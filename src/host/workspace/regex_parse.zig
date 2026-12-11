//! Recursive-descent regex compiler targeting the Thompson NFA bytecode in `regex.zig`.
const regex = @import("regex.zig");

const CharClass = regex.CharClass;
const Inst = regex.Inst;
const Program = regex.Program;

pub const CompileError = error{
    InvalidPattern,
    TooLarge,
};

pub fn compile(pattern: []const u8, case_insensitive: bool) CompileError!Program {
    if (pattern.len == 0) return error.InvalidPattern;
    if (pattern.len > regex.max_pattern_bytes) return error.TooLarge;
    var compiler: Compiler = .{
        .pattern = pattern,
        .prog = .{ .case_insensitive = case_insensitive },
    };
    try compiler.parseAlternation();
    if (compiler.pos != pattern.len) return error.InvalidPattern;
    _ = try compiler.emit(.{ .op = .match });
    return compiler.prog;
}

const Compiler = struct {
    pattern: []const u8,
    pos: usize = 0,
    depth: usize = 0,
    prog: Program = .{},

    fn parseAlternation(self: *Compiler) CompileError!void {
        var branch_start = self.prog.inst_len;
        try self.parseConcat();
        while (self.peek() == '|') {
            self.pos += 1;
            const split_pc = try self.insertSplitAt(branch_start);
            const jmp_pc = try self.emit(.{ .op = .jmp });
            const right_start = self.prog.inst_len;
            try self.parseConcat();
            const end_pc = self.prog.inst_len;
            self.prog.insts[split_pc] = .{ .op = .split, .a = split_pc + 1, .b = right_start };
            self.prog.insts[jmp_pc] = .{ .op = .jmp, .a = end_pc };
            branch_start = split_pc;
        }
    }

    fn parseConcat(self: *Compiler) CompileError!void {
        while (self.peek()) |ch| {
            if (ch == '|' or ch == ')') break;
            const atom_start = self.prog.inst_len;
            try self.parseAtom();
            try self.parseQuantifier(atom_start);
        }
    }

    fn parseAtom(self: *Compiler) CompileError!void {
        const ch = self.next() orelse return error.InvalidPattern;
        switch (ch) {
            '.' => _ = try self.emit(.{ .op = .any }),
            '^' => _ = try self.emit(.{ .op = .anchor_start }),
            '$' => _ = try self.emit(.{ .op = .anchor_end }),
            '(' => try self.parseGroup(),
            '[' => try self.parseCharClass(),
            '\\' => try self.parseEscape(),
            '*', '+', '?', ')' => return error.InvalidPattern,
            else => _ = try self.emit(.{ .op = .lit, .a = ch }),
        }
    }

    fn parseGroup(self: *Compiler) CompileError!void {
        if (self.depth >= regex.max_group_depth) return error.InvalidPattern;
        self.depth += 1;
        defer self.depth -= 1;
        if (self.pos + 1 < self.pattern.len and
            self.pattern[self.pos] == '?' and
            self.pattern[self.pos + 1] == ':')
        {
            self.pos += 2;
        }
        try self.parseAlternation();
        if (self.next() != ')') return error.InvalidPattern;
    }

    fn parseQuantifier(self: *Compiler, atom_start: u16) CompileError!void {
        const ch = self.peek() orelse return;
        switch (ch) {
            '*' => {
                self.pos += 1;
                self.consumeLazyHint();
                try self.applyStar(atom_start);
            },
            '+' => {
                self.pos += 1;
                self.consumeLazyHint();
                try self.applyPlus(atom_start);
            },
            '?' => {
                self.pos += 1;
                self.consumeLazyHint();
                try self.applyQuestion(atom_start);
            },
            '{' => try self.tryParseRepeat(atom_start),
            else => {},
        }
    }

    fn consumeLazyHint(self: *Compiler) void {
        if (self.peek() == '?') self.pos += 1;
    }

    fn applyStar(self: *Compiler, atom_start: u16) CompileError!void {
        const split_pc = try self.insertSplitAt(atom_start);
        _ = try self.emit(.{ .op = .jmp, .a = split_pc });
        const exit_pc = self.prog.inst_len;
        self.prog.insts[split_pc] = .{ .op = .split, .a = split_pc + 1, .b = exit_pc };
    }

    fn applyPlus(self: *Compiler, atom_start: u16) CompileError!void {
        const split_pc = try self.emit(.{ .op = .split });
        self.prog.insts[split_pc] = .{ .op = .split, .a = atom_start, .b = self.prog.inst_len };
    }

    fn applyQuestion(self: *Compiler, atom_start: u16) CompileError!void {
        const split_pc = try self.insertSplitAt(atom_start);
        const exit_pc = self.prog.inst_len;
        self.prog.insts[split_pc] = .{ .op = .split, .a = split_pc + 1, .b = exit_pc };
    }

    fn tryParseRepeat(self: *Compiler, atom_start: u16) CompileError!void {
        const saved = self.pos;
        const spec = self.readRepeatBounds() orelse {
            self.pos = saved;
            return;
        };
        self.consumeLazyHint();
        try self.applyRepeat(atom_start, spec.min, spec.max);
    }

    const RepeatSpec = struct { min: usize, max: ?usize };

    fn readRepeatBounds(self: *Compiler) ?RepeatSpec {
        if (self.next() != '{') return null;
        const min_val = self.readDigits() orelse return null;
        if (min_val > regex.max_repeat) return null;
        if (self.peek() == '}') {
            self.pos += 1;
            return .{ .min = min_val, .max = min_val };
        }
        if (self.next() != ',') return null;
        if (self.peek() == '}') {
            self.pos += 1;
            return .{ .min = min_val, .max = null };
        }
        const max_val = self.readDigits() orelse return null;
        if (max_val < min_val or max_val > regex.max_repeat) return null;
        if (self.next() != '}') return null;
        return .{ .min = min_val, .max = max_val };
    }

    fn readDigits(self: *Compiler) ?usize {
        var value: usize = 0;
        var count: usize = 0;
        while (self.peek()) |ch| {
            if (ch < '0' or ch > '9') break;
            self.pos += 1;
            value = value * 10 + (ch - '0');
            count += 1;
            if (value > regex.max_repeat) return null;
        }
        return if (count == 0) null else value;
    }

    fn applyRepeat(self: *Compiler, atom_start: u16, min_count: usize, max_count: ?usize) CompileError!void {
        const atom_len = self.prog.inst_len - atom_start;
        if (atom_len == 0) return;
        var saved: [regex.max_insts]Inst = undefined;
        @memcpy(saved[0..atom_len], self.prog.insts[atom_start..self.prog.inst_len]);
        self.prog.inst_len = atom_start;

        var i: usize = 0;
        while (i < min_count) : (i += 1) {
            try self.appendRelocated(saved[0..atom_len], atom_start);
        }
        if (max_count) |upper| {
            while (i < upper) : (i += 1) {
                const start = self.prog.inst_len;
                try self.appendRelocated(saved[0..atom_len], atom_start);
                try self.applyQuestion(start);
            }
        } else {
            const start = self.prog.inst_len;
            try self.appendRelocated(saved[0..atom_len], atom_start);
            try self.applyStar(start);
        }
    }

    fn appendRelocated(self: *Compiler, slice: []const Inst, orig_start: u16) CompileError!void {
        const dst_start = self.prog.inst_len;
        if (@as(usize, dst_start) + slice.len > regex.max_insts) return error.TooLarge;
        for (slice) |inst| {
            var copy = inst;
            if (copy.op == .jmp) {
                copy.a = dst_start + (copy.a - orig_start);
            } else if (copy.op == .split) {
                copy.a = dst_start + (copy.a - orig_start);
                copy.b = dst_start + (copy.b - orig_start);
            }
            self.prog.insts[self.prog.inst_len] = copy;
            self.prog.inst_len += 1;
        }
    }

    fn parseEscape(self: *Compiler) CompileError!void {
        const ch = self.next() orelse return error.InvalidPattern;
        if (shorthandClass(ch)) |cc| {
            const id = try self.addClass(cc);
            _ = try self.emit(.{ .op = .class, .a = id });
            return;
        }
        _ = try self.emit(.{ .op = .lit, .a = escapeChar(ch) });
    }

    fn parseCharClass(self: *Compiler) CompileError!void {
        var cc: CharClass = .{};
        var negated = false;
        if (self.peek() == '^') {
            self.pos += 1;
            negated = true;
        }
        var first = true;
        while (self.peek()) |ch| {
            if (ch == ']' and !first) {
                self.pos += 1;
                if (negated) cc.invert();
                const id = try self.addClass(cc);
                _ = try self.emit(.{ .op = .class, .a = id });
                return;
            }
            first = false;
            try self.parseClassItem(&cc);
        }
        return error.InvalidPattern;
    }

    fn parseClassItem(self: *Compiler, cc: *CharClass) CompileError!void {
        const item = try self.readClassAtom();
        if (item.shorthand) |sh| {
            cc.merge(sh);
            return;
        }
        if (self.peek() == '-' and self.pos + 1 < self.pattern.len and self.pattern[self.pos + 1] != ']') {
            self.pos += 1;
            const end_item = try self.readClassAtom();
            if (end_item.shorthand != null or end_item.byte < item.byte) return error.InvalidPattern;
            cc.addRange(item.byte, end_item.byte, self.prog.case_insensitive);
            return;
        }
        cc.addFolded(item.byte, self.prog.case_insensitive);
    }

    const ClassAtom = struct { byte: u8 = 0, shorthand: ?CharClass = null };

    fn readClassAtom(self: *Compiler) CompileError!ClassAtom {
        const ch = self.next() orelse return error.InvalidPattern;
        if (ch != '\\') return .{ .byte = ch };
        const esc = self.next() orelse return error.InvalidPattern;
        if (shorthandClass(esc)) |sh| return .{ .shorthand = sh };
        return .{ .byte = escapeChar(esc) };
    }

    fn insertSplitAt(self: *Compiler, index: u16) CompileError!u16 {
        if (self.prog.inst_len >= regex.max_insts) return error.TooLarge;
        var i: usize = self.prog.inst_len;
        while (i > index) : (i -= 1) {
            var inst = self.prog.insts[i - 1];
            if (inst.op == .jmp) {
                inst.a += 1;
            } else if (inst.op == .split) {
                inst.a += 1;
                inst.b += 1;
            }
            self.prog.insts[i] = inst;
        }
        self.prog.insts[index] = .{ .op = .split };
        self.prog.inst_len += 1;
        return index;
    }

    fn emit(self: *Compiler, inst: Inst) CompileError!u16 {
        if (self.prog.inst_len >= regex.max_insts) return error.TooLarge;
        const pc = self.prog.inst_len;
        self.prog.insts[pc] = inst;
        self.prog.inst_len += 1;
        return pc;
    }

    fn addClass(self: *Compiler, cc: CharClass) CompileError!u16 {
        if (self.prog.class_len >= regex.max_classes) return error.TooLarge;
        const id = self.prog.class_len;
        self.prog.classes[id] = cc;
        self.prog.class_len += 1;
        return id;
    }

    fn peek(self: *const Compiler) ?u8 {
        if (self.pos >= self.pattern.len) return null;
        return self.pattern[self.pos];
    }

    fn next(self: *Compiler) ?u8 {
        if (self.pos >= self.pattern.len) return null;
        const ch = self.pattern[self.pos];
        self.pos += 1;
        return ch;
    }
};

fn shorthandClass(ch: u8) ?CharClass {
    return switch (ch) {
        'd' => CharClass.digits(),
        'D' => blk: {
            var cc = CharClass.digits();
            cc.invert();
            break :blk cc;
        },
        'w' => CharClass.word(),
        'W' => blk: {
            var cc = CharClass.word();
            cc.invert();
            break :blk cc;
        },
        's' => CharClass.space(),
        'S' => blk: {
            var cc = CharClass.space();
            cc.invert();
            break :blk cc;
        },
        else => null,
    };
}

fn escapeChar(ch: u8) u8 {
    return switch (ch) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        else => ch,
    };
}
