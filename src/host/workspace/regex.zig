//! Bounded Thompson NFA regular expression engine (linear-time, no backtracking).
const std = @import("std");

const parse = @import("regex_parse.zig");

pub const max_pattern_bytes: usize = 512;
pub const max_insts: usize = 512;
pub const max_classes: usize = 64;
pub const max_group_depth: usize = 32;
pub const max_repeat: usize = 32;

pub const Op = enum(u8) {
    lit,
    any,
    class,
    anchor_start,
    anchor_end,
    jmp,
    split,
    match,
};

pub const Inst = struct {
    op: Op,
    a: u16 = 0,
    b: u16 = 0,
};

pub const CharClass = struct {
    bits: [4]u64 = .{ 0, 0, 0, 0 },

    pub fn add(self: *CharClass, ch: u8) void {
        const lane = ch >> 6;
        const bit: u6 = @truncate(ch);
        self.bits[lane] |= @as(u64, 1) << bit;
    }

    pub fn addFolded(self: *CharClass, ch: u8, case_insensitive: bool) void {
        self.add(ch);
        if (case_insensitive) {
            self.add(std.ascii.toLower(ch));
            self.add(std.ascii.toUpper(ch));
        }
    }

    pub fn addRange(self: *CharClass, lo: u8, hi: u8, case_insensitive: bool) void {
        var ch: u16 = lo;
        while (ch <= hi) : (ch += 1) {
            self.addFolded(@intCast(ch), case_insensitive);
        }
    }

    pub fn merge(self: *CharClass, other: CharClass) void {
        for (&self.bits, other.bits) |*dst, src| {
            dst.* |= src;
        }
    }

    pub fn invert(self: *CharClass) void {
        for (&self.bits) |*lane| {
            lane.* = ~lane.*;
        }
    }

    pub fn contains(self: *const CharClass, ch: u8) bool {
        const lane = ch >> 6;
        const bit: u6 = @truncate(ch);
        return (self.bits[lane] & (@as(u64, 1) << bit)) != 0;
    }

    pub fn digits() CharClass {
        var cc: CharClass = .{};
        cc.addRange('0', '9', false);
        return cc;
    }

    pub fn word() CharClass {
        var cc: CharClass = .{};
        cc.addRange('0', '9', false);
        cc.addRange('A', 'Z', false);
        cc.addRange('a', 'z', false);
        cc.add('_');
        return cc;
    }

    pub fn space() CharClass {
        var cc: CharClass = .{};
        for (" \t\r\n\x0b\x0c") |ch| {
            cc.add(ch);
        }
        return cc;
    }
};

pub const Match = struct {
    start: usize,
    end: usize,
};

pub const Program = struct {
    insts: [max_insts]Inst = undefined,
    inst_len: u16 = 0,
    classes: [max_classes]CharClass = undefined,
    class_len: u16 = 0,
    case_insensitive: bool = false,

    pub fn compile(pattern: []const u8, case_insensitive: bool) !Program {
        return parse.compile(pattern, case_insensitive);
    }

    pub fn isMatch(self: *const Program, input: []const u8) bool {
        return self.findFrom(input, 0) != null;
    }

    pub fn find(self: *const Program, input: []const u8) ?Match {
        return self.findFrom(input, 0);
    }

    pub fn findFrom(self: *const Program, input: []const u8, from: usize) ?Match {
        if (from > input.len or self.inst_len == 0) return null;
        var vm: Vm = .{ .prog = self, .input = input };
        return vm.run(from);
    }
};

const StateSet = struct {
    list: [max_insts]u16 = undefined,
    len: u16 = 0,
    gen: [max_insts]u32 = @splat(0),
    start: [max_insts]usize = @splat(0),
};

const Vm = struct {
    prog: *const Program,
    input: []const u8,
    curr: StateSet = .{},
    next: StateSet = .{},
    step_gen: u32 = 1,
    found: bool = false,
    best_start: usize = 0,
    best_end: usize = 0,

    fn run(self: *Vm, from: usize) ?Match {
        var i: usize = from;
        while (i <= self.input.len) : (i += 1) {
            if (!self.found) {
                self.addState(&self.curr, 0, i, i);
            }
            if (self.curr.len == 0 and self.found) break;
            if (i == self.input.len) break;
            self.stepByte(i);
            self.swapSets();
        }
        if (!self.found) return null;
        return .{ .start = self.best_start, .end = self.best_end };
    }

    fn stepByte(self: *Vm, i: usize) void {
        self.step_gen +%= 1;
        if (self.step_gen == 0) self.resetGens();
        const ch = self.input[i];
        var idx: u16 = 0;
        while (idx < self.curr.len) : (idx += 1) {
            const pc = self.curr.list[idx];
            const st = self.curr.start[pc];
            if (self.found and st > self.best_start) continue;
            if (self.matchesConsuming(self.prog.insts[pc], ch)) {
                self.addState(&self.next, pc + 1, st, i + 1);
            }
        }
    }

    fn matchesConsuming(self: *const Vm, inst: Inst, ch: u8) bool {
        return switch (inst.op) {
            .lit => matchLit(@intCast(inst.a), ch, self.prog.case_insensitive),
            .any => ch != '\n',
            .class => self.prog.classes[inst.a].contains(ch),
            else => false,
        };
    }

    fn addState(self: *Vm, set: *StateSet, start_pc: u16, start_pos: usize, pos: usize) void {
        var stack: [max_insts]u16 = undefined;
        var sp: usize = 0;
        if (start_pc >= self.prog.inst_len) return;
        stack[sp] = start_pc;
        sp += 1;

        var ops: usize = 0;
        while (sp > 0 and ops < max_insts * 2) : (ops += 1) {
            sp -= 1;
            const pc = stack[sp];
            if (!self.claimState(set, pc, start_pos)) continue;
            self.expandInst(set, pc, start_pos, pos, &stack, &sp);
        }
    }

    fn claimState(self: *Vm, set: *StateSet, pc: u16, start_pos: usize) bool {
        if (pc >= self.prog.inst_len) return false;
        if (self.found and start_pos > self.best_start) return false;
        if (set.gen[pc] == self.step_gen) {
            if (set.start[pc] <= start_pos) return false;
            set.start[pc] = start_pos;
            return isEpsilon(self.prog.insts[pc].op);
        }
        set.gen[pc] = self.step_gen;
        set.start[pc] = start_pos;
        if (!isEpsilon(self.prog.insts[pc].op)) {
            set.list[set.len] = pc;
            set.len += 1;
        }
        return true;
    }

    fn expandInst(
        self: *Vm,
        _: *StateSet,
        pc: u16,
        start_pos: usize,
        pos: usize,
        stack: *[max_insts]u16,
        sp: *usize,
    ) void {
        const inst = self.prog.insts[pc];
        switch (inst.op) {
            .jmp => pushPc(stack, sp, inst.a),
            .split => {
                pushPc(stack, sp, inst.b);
                pushPc(stack, sp, inst.a);
            },
            .anchor_start => if (pos == 0) pushPc(stack, sp, pc + 1),
            .anchor_end => if (pos == self.input.len) pushPc(stack, sp, pc + 1),
            .match => self.recordMatch(start_pos, pos),
            else => {},
        }
    }

    fn recordMatch(self: *Vm, start_pos: usize, end_pos: usize) void {
        if (!self.found or start_pos < self.best_start or (start_pos == self.best_start and end_pos > self.best_end)) {
            self.found = true;
            self.best_start = start_pos;
            self.best_end = end_pos;
        }
    }

    fn swapSets(self: *Vm) void {
        const tmp = self.curr;
        self.curr = self.next;
        self.next = tmp;
        self.next.len = 0;
    }

    fn resetGens(self: *Vm) void {
        @memset(&self.curr.gen, 0);
        @memset(&self.next.gen, 0);
        self.step_gen = 1;
    }
};

fn pushPc(stack: *[max_insts]u16, sp: *usize, pc: u16) void {
    if (sp.* < stack.len) {
        stack[sp.*] = pc;
        sp.* += 1;
    }
}

fn isEpsilon(op: Op) bool {
    return switch (op) {
        .jmp, .split, .anchor_start, .anchor_end, .match => true,
        else => false,
    };
}

fn matchLit(expected: u8, actual: u8, case_insensitive: bool) bool {
    if (expected == actual) return true;
    if (!case_insensitive) return false;
    return std.ascii.toLower(expected) == std.ascii.toLower(actual);
}
