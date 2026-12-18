//! One sampled call stack, innermost first, as code addresses with the
//! Thumb bit cleared (RA8EMU-956, for the sampler of RA8EMU-953).
//!
//! Where an FDE covers the pc the stack is what unwind.walk finds. Where
//! none does it follows the AAPCS frame record Zig and clang keep with
//! frame pointers on Thumb (push {r7, lr}; mov r7, sp): [r7] is the
//! caller's r7 and [r7+4] the return address. A leaf keeps no record, so
//! lr names its caller, except when lr is the record's own saved lr (a
//! non-leaf past its prologue) or falls in the pc's own function (a stale
//! lr left by a call that already returned), which only a function-start
//! lookup can tell.
const std = @import("std");

const dwarf_frame = @import("../dwarf/frame.zig");
const unwind = @import("../unwind/unwind.zig");

pub const limits = struct {
    pub const fp: usize = 7;
    pub const lr: usize = 14;
};

/// Where the function holding an address starts, or null when none does.
pub const Starts = struct {
    context: *const anyopaque,
    startFn: *const fn (context: *const anyopaque, address: u32) ?u32,

    fn same(self: Starts, a: u32, b: u32) bool {
        const first = self.startFn(self.context, a) orelse return false;
        const second = self.startFn(self.context, b) orelse return false;
        return first == second;
    }
};

/// Write the stack into `into` and say how many frames it holds. `psp` is
/// the live Process stack pointer, for a walk out of a handler.
pub fn stackOf(
    frame: []const u8,
    registers: unwind.Registers,
    psp: u32,
    memory: anytype,
    starts: ?Starts,
    into: []u32,
) usize {
    if (into.len == 0) return 0;
    const covered = (dwarf_frame.find(frame, registers[unwind.limits.pc]) catch null) != null;
    if (!covered) return framePointer(registers, memory, starts, into);
    var walked: [unwind.limits.frames]unwind.Frame = undefined;
    const count = unwind.walk(frame, registers, psp, memory, walked[0..@min(into.len, walked.len)]);
    for (walked[0..count], into[0..count]) |found, *address| {
        address.* = found.pc & ~@as(u32, 1);
    }
    return count;
}

fn framePointer(registers: unwind.Registers, memory: anytype, starts: ?Starts, into: []u32) usize {
    const pc = registers[unwind.limits.pc] & ~@as(u32, 1);
    into[0] = pc;
    var count: usize = 1;
    var fp = registers[limits.fp];
    if (code(registers[limits.lr])) |lr| {
        const pushed = if (record(memory, fp)) |own| own.ret == lr else false;
        const stale = if (starts) |lookup| lookup.same(pc, lr) or calledElsewhere(memory, lookup, lr, pc) else false;
        if (!pushed and !stale and count < into.len) {
            into[count] = lr;
            count += 1;
        }
    }
    while (count < into.len) {
        const found = record(memory, fp) orelse break;
        into[count] = found.ret;
        count += 1;
        if (found.next <= fp) break;
        fp = found.next;
    }
    return count;
}

/// lr sits just after a direct BL whose target is a function other than the
/// pc's: that call already returned, so lr is left over from it
/// (RA8EMU-971). An indirect call can't be checked and keeps lr.
fn calledElsewhere(memory: anytype, starts: Starts, lr: u32, pc: u32) bool {
    const first = halfAt(memory, lr -% 4) orelse return false;
    const second = halfAt(memory, lr -% 2) orelse return false;
    if (first & 0xF800 != 0xF000 or second & 0xD000 != 0xD000) return false;
    const called = starts.startFn(starts.context, lr +% branchOffset(first, second)) orelse return false;
    const own = starts.startFn(starts.context, pc) orelse return false;
    return called != own;
}

/// The signed offset a 32-bit BL adds to the address after it.
fn branchOffset(first: u16, second: u16) u32 {
    const s: u32 = (first >> 10) & 1;
    const j1: u32 = (second >> 13) & 1;
    const j2: u32 = (second >> 11) & 1;
    const imm10: u32 = first & 0x3FF;
    const imm11: u32 = second & 0x7FF;
    const imm = s << 24 | (~(j1 ^ s) & 1) << 23 | (~(j2 ^ s) & 1) << 22 | imm10 << 12 | imm11 << 1;
    return @bitCast(@as(i32, @bitCast(imm << 7)) >> 7);
}

fn halfAt(memory: anytype, address: u32) ?u16 {
    const word = memory.readWord(address & ~@as(u32, 3)) catch return null;
    return @truncate(if (address & 2 != 0) word >> 16 else word);
}

const Record = struct { next: u32, ret: u32 };

fn record(memory: anytype, fp: u32) ?Record {
    if (fp == 0 or fp % 4 != 0) return null;
    const next = memory.readWord(fp) catch return null;
    const ret = code(memory.readWord(fp +% 4) catch return null) orelse return null;
    return .{ .next = next, .ret = ret };
}

/// A return address as code, or null for zero and EXC_RETURN values.
fn code(address: u32) ?u32 {
    const cleared = address & ~@as(u32, 1);
    if (cleared == 0 or address >= unwind.limits.exc_return) return null;
    return cleared;
}

const test_self = @This();

const stack_walk = test_self;

/// Words at a few places; anything else is unreadable.
const Memory = struct {
    regions: []const Region,

    const Region = struct { base: u32, words: []const u32 };

    pub fn readWord(self: Memory, address: u32) !u32 {
        for (self.regions) |region| {
            if (address < region.base or address % 4 != 0) continue;
            const index = (address - region.base) / 4;
            if (index < region.words.len) return region.words[index];
        }
        return error.Unreadable;
    }
};

fn entry(list: *std.Io.Writer, head: []const u8, program: []const u8) !void {
    try list.writeInt(u32, @intCast(head.len + program.len), .little);
    try list.writeAll(head);
    try list.writeAll(program);
}

fn fde(list: *std.Io.Writer, start: u32, range: u32, program: []const u8) !void {
    var head: [12]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], 0, .little);
    std.mem.writeInt(u32, head[4..8], start, .little);
    std.mem.writeInt(u32, head[8..12], range, .little);
    try entry(list, &head, program);
}

/// Leaf 0x1000..0x1010; caller 0x1010..0x1020 that pushes {r4, lr} at
/// 0x1012; outer 0x1030..0x1040 that never moves sp. Nothing covers 0x2000.
fn table(into: []u8) ![]const u8 {
    var list: std.Io.Writer = .fixed(into);
    const cie_head = [_]u8{ 0xff, 0xff, 0xff, 0xff, 4, 0, 4, 0, 0x02, 0x7c, 0x0e };
    try entry(&list, &cie_head, &.{ 0x0c, 0x0d, 0x00 });
    try fde(&list, 0x1000, 0x10, &.{});
    try fde(&list, 0x1010, 0x10, &.{ 0x41, 0x0e, 0x08, 0x8e, 0x01, 0x84, 0x02 });
    try fde(&list, 0x1030, 0x10, &.{});
    return list.buffered();
}

fn stopped(pc: u32, lr: u32, fp: u32, sp: u32) unwind.Registers {
    var registers = std.mem.zeroes(unwind.Registers);
    registers[unwind.limits.pc] = pc;
    registers[stack_walk.limits.lr] = lr;
    registers[stack_walk.limits.fp] = fp;
    registers[unwind.limits.sp] = sp;
    return registers;
}

/// Two frame records: one at 0x200 returning to 0x2200, whose caller's
/// record at 0x210 returns to 0x2300 and ends the chain.
const chain: Memory = .{ .regions = &.{
    .{ .base = 0x200, .words = &.{ 0x210, 0x2201 } },
    .{ .base = 0x210, .words = &.{ 0, 0x2301 } },
} };

fn test_walked(registers: unwind.Registers, memory: Memory, starts: ?stack_walk.Starts, into: []u32) ![]const u32 {
    var bytes: [128]u8 = undefined;
    const frame = try table(&bytes);
    return into[0..stack_walk.stackOf(frame, registers, 0, memory, starts, into)];
}

test "where CFI covers the pc the stack is what the unwinder walks" {
    const pushed: Memory = .{ .regions = &.{.{ .base = 0x100, .words = &.{ 0x44, 0x1035 } }} };
    var into: [8]u32 = undefined;
    const stack = try test_walked(stopped(0x1004, 0x1015, 0, 0x100), pushed, null, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x1004, 0x1014, 0x1034 }, stack);
}

test "a leaf without CFI names its caller by lr, then the frame records" {
    var into: [8]u32 = undefined;
    const stack = try test_walked(stopped(0x2004, 0x2101, 0x200, 0x1f0), chain, null, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x2004, 0x2100, 0x2200, 0x2300 }, stack);
}

test "a non-leaf past its prologue is not named twice through lr" {
    var into: [8]u32 = undefined;
    const stack = try test_walked(stopped(0x2004, 0x2201, 0x200, 0x1f0), chain, null, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x2004, 0x2200, 0x2300 }, stack);
}

fn startOf(_: *const anyopaque, address: u32) ?u32 {
    if (address >= 0x2000 and address < 0x2100) return 0x2000;
    return null;
}

test "a stale lr inside the pc's own function is dropped" {
    const starts: stack_walk.Starts = .{ .context = undefined, .startFn = startOf };
    var into: [8]u32 = undefined;
    const stack = try test_walked(stopped(0x2040, 0x2009, 0x200, 0x1f0), chain, starts, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x2040, 0x2200, 0x2300 }, stack);
}

fn startsOf(_: *const anyopaque, address: u32) ?u32 {
    if (address >= 0x2000 and address < 0x2600) return address & ~@as(u32, 0xFF);
    return null;
}

/// The chain, plus a `bl 0x2400` at 0x2104 (so returning to 0x2108).
const test_called: Memory = .{ .regions = &.{
    .{ .base = 0x200, .words = &.{ 0x210, 0x2201 } },
    .{ .base = 0x210, .words = &.{ 0, 0x2301 } },
    .{ .base = 0x2104, .words = &.{0xF97C_F000} },
} };

test "an lr left over from a call that already returned is dropped" {
    const starts: stack_walk.Starts = .{ .context = undefined, .startFn = startsOf };
    var into: [8]u32 = undefined;
    const back = try test_walked(stopped(0x2040, 0x2109, 0x200, 0x1f0), test_called, starts, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x2040, 0x2200, 0x2300 }, back);
    const inside = try test_walked(stopped(0x2404, 0x2109, 0x200, 0x1f0), test_called, starts, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x2404, 0x2108, 0x2200, 0x2300 }, inside);
}

test "an EXC_RETURN lr is no caller, and a bad frame pointer ends the walk" {
    var into: [8]u32 = undefined;
    try std.testing.expectEqualSlices(
        u32,
        &.{ 0x2004, 0x2200, 0x2300 },
        try test_walked(stopped(0x2004, 0xFFFF_FFFD, 0x200, 0x1f0), chain, null, &into),
    );
    try std.testing.expectEqualSlices(
        u32,
        &.{ 0x2004, 0x2100 },
        try test_walked(stopped(0x2004, 0x2101, 0x202, 0x1f0), chain, null, &into),
    );
}

test "a short buffer keeps the innermost frames" {
    var into: [2]u32 = undefined;
    const stack = try test_walked(stopped(0x2004, 0x2101, 0x200, 0x1f0), chain, null, &into);
    try std.testing.expectEqualSlices(u32, &.{ 0x2004, 0x2100 }, stack);
}
