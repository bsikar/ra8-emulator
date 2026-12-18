//! Walking the call chain with .debug_frame: from one frame's registers to
//! its caller's, and on until the information runs out.
//!
//! A caller's pc is the return address its callee was given, so it is
//! looked up one byte back: a call that ends a function returns past its
//! last byte, into whatever comes next. An EXC_RETURN in the return
//! register means the frame is a handler: the walk steps out through the
//! stacked exception frame (unwind/exception.zig) to the interrupted pc,
//! which is looked up as it is, since nothing called from there.
const std = @import("std");

const core_view = @import("../core_view.zig");
const dwarf_frame = @import("../dwarf/frame.zig");
pub const exception = @import("exception.zig");

pub const limits = struct {
    /// The most frames one backtrace prints.
    pub const frames: usize = 32;
    /// A return address at or above this is an EXC_RETURN value, which
    /// tells the core how to leave a handler rather than where to go.
    pub const exc_return: u32 = 0xF000_0000;
    pub const sp: usize = 13;
    pub const pc: usize = 15;
};

/// One frame of a backtrace. `exact` says the pc is the instruction the
/// frame stopped on (the innermost, or one an exception interrupted)
/// rather than a return address, which belongs to the call before it.
pub const Frame = struct {
    pc: u32,
    exact: bool = false,
};

/// r0 to r15, indexed the way DWARF numbers them.
pub const Registers = [dwarf_frame.limits.registers]u32;

const order = [_]core_view.Cortex{ .r0, .r1, .r2, .r3, .r4, .r5, .r6, .r7, .r8, .r9, .r10, .r11, .r12, .sp, .lr, .pc };

/// The core's registers, in DWARF order.
pub fn registersOf(core: core_view.View) core_view.Error!Registers {
    var registers: Registers = undefined;
    for (order, 0..) |which, index| {
        registers[index] = try core.register(which);
    }
    return registers;
}

/// The caller's registers, or null when no FDE covers this frame or the
/// compiler kept no return address. `innermost` is the frame the core is
/// stopped in, whose pc is the instruction itself rather than a return.
pub fn caller(frame: []const u8, registers: Registers, innermost: bool, memory: anytype) !?Registers {
    const pc = registers[limits.pc];
    const lookup = if (innermost) pc else pc -% 1;
    const fde = try dwarf_frame.find(frame, lookup) orelse return null;
    const row = try dwarf_frame.rowAt(fde, lookup);
    const returns = std.math.cast(u8, fde.cie.return_register) orelse return null;
    if (returns >= dwarf_frame.limits.registers) return null;
    const cfa = wrap(registers[row.cfa.register], row.cfa.offset);
    var next = registers;
    for (row.rules, 0..) |rule, index| {
        switch (rule) {
            .same => {},
            .undefined => if (index == returns) return null,
            .offset => |offset| next[index] = try memory.readWord(wrap(cfa, offset)),
            .register => |from| next[index] = registers[from],
        }
    }
    next[limits.sp] = cfa;
    next[limits.pc] = next[returns];
    return next;
}

fn wrap(base: u32, offset: i64) u32 {
    return base +% @as(u32, @truncate(@as(u64, @bitCast(offset))));
}

/// The call chain from `start`, innermost first, into `into`. How many
/// frames it found; one means the frame has no usable CFI. `psp` is the
/// live Process stack pointer, where a thread's exception frame sits.
pub fn walk(frame: []const u8, start: Registers, psp: u32, memory: anytype, into: []Frame) usize {
    if (into.len == 0) return 0;
    into[0] = .{ .pc = start[limits.pc], .exact = true };
    var registers = start;
    var count: usize = 1;
    while (count < into.len) : (count += 1) {
        var next = (caller(frame, registers, into[count - 1].exact, memory) catch null) orelse break;
        const exact = next[limits.pc] >= limits.exc_return;
        if (exact) next = exception.interrupted(next[limits.pc], next, psp, memory) catch break;
        const pc = next[limits.pc] & ~@as(u32, 1);
        if (pc == 0 or pc >= limits.exc_return) break;
        if (pc == registers[limits.pc] and next[limits.sp] == registers[limits.sp]) break;
        registers = next;
        registers[limits.pc] = pc;
        into[count] = .{ .pc = pc, .exact = exact };
    }
    return count;
}

const test_self = @This();

const test_unwind = test_self;

/// Words from `base` up; anything else is unreadable.
const Memory = struct {
    base: u32,
    words: []const u32,

    pub fn readWord(self: Memory, address: u32) !u32 {
        if (address < self.base or address % 4 != 0) return error.Unreadable;
        const index = (address - self.base) / 4;
        if (index >= self.words.len) return error.Unreadable;
        return self.words[index];
    }
};

/// The caller's saved r4, then its saved lr, at 0x100.
fn pushed(lr: u32) Memory {
    const words = std.testing.allocator.alloc(u32, 2) catch |err| @panic(@errorName(err));
    words[0] = 0x44;
    words[1] = lr;
    return .{ .base = 0x100, .words = words };
}

fn expectFrames(expected: []const test_unwind.Frame, actual: []const test_unwind.Frame) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        try std.testing.expectEqual(want, got);
    }
}

fn entry(list: *std.Io.Writer, head: []const u8, program: []const u8) !void {
    try list.writeInt(u32, @intCast(head.len + program.len), .little);
    try list.writeAll(head);
    try list.writeAll(program);
}

fn test_fde(list: *std.Io.Writer, start: u32, range: u32, program: []const u8) !void {
    var head: [12]u8 = undefined;
    std.mem.writeInt(u32, head[0..4], 0, .little);
    std.mem.writeInt(u32, head[4..8], start, .little);
    std.mem.writeInt(u32, head[8..12], range, .little);
    try entry(list, &head, program);
}

/// Leaf 0x1000..0x1010; caller 0x1010..0x1020 that pushes {r4, lr} at
/// 0x1012; outer 0x1030..0x1040 that never moves sp; a handler
/// 0x1040..0x1050 that keeps its EXC_RETURN in lr.
fn build(list: *std.Io.Writer) !void {
    const cie_head = [_]u8{ 0xff, 0xff, 0xff, 0xff, 4, 0, 4, 0, 0x02, 0x7c, 0x0e };
    try entry(list, &cie_head, &.{ 0x0c, 0x0d, 0x00 });
    try test_fde(list, 0x1000, 0x10, &.{});
    try test_fde(list, 0x1010, 0x10, &.{ 0x41, 0x0e, 0x08, 0x8e, 0x01, 0x84, 0x02 });
    try test_fde(list, 0x1030, 0x10, &.{});
    try test_fde(list, 0x1040, 0x10, &.{});
}

fn test_stopped(pc: u32) test_unwind.Registers {
    var registers = std.mem.zeroes(test_unwind.Registers);
    registers[4] = 0x99;
    registers[13] = 0x100;
    registers[14] = 0x1021;
    registers[15] = pc;
    return registers;
}

test "the caller's sp is the CFA and its saved registers come off the stack" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try build(&list.writer);
    const memory = pushed(0x1035);
    defer std.testing.allocator.free(memory.words);
    var inner = test_stopped(0x1004);
    inner[15] = 0x1020;
    const outer = (try test_unwind.caller(list.written(), inner, false, memory)).?;
    try std.testing.expectEqual(@as(u32, 0x108), outer[13]);
    try std.testing.expectEqual(@as(u32, 0x44), outer[4]);
    try std.testing.expectEqual(@as(u32, 0x1035), outer[15]);
}

test "the walk looks a return address up one byte back and stops when nothing moves" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try build(&list.writer);
    var pcs: [test_unwind.limits.frames]test_unwind.Frame = undefined;
    const memory = pushed(0x1035);
    defer std.testing.allocator.free(memory.words);
    const count = test_unwind.walk(list.written(), test_stopped(0x1004), 0, memory, &pcs);
    try expectFrames(&.{ .{ .pc = 0x1004, .exact = true }, .{ .pc = 0x1020 }, .{ .pc = 0x1034 } }, pcs[0..count]);
}

test "a frame that cannot be unwound ends the walk" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try build(&list.writer);
    var pcs: [test_unwind.limits.frames]test_unwind.Frame = undefined;
    const lost = pushed(0);
    defer std.testing.allocator.free(lost.words);
    try std.testing.expectEqual(@as(usize, 2), test_unwind.walk(list.written(), test_stopped(0x1004), 0, lost, &pcs));
    try std.testing.expectEqual(@as(usize, 1), test_unwind.walk(list.written(), test_stopped(0x2000), 0, lost, &pcs));
    try std.testing.expectEqual(
        @as(usize, 0),
        test_unwind.walk(list.written(), test_stopped(0x1004), 0, lost, pcs[0..0]),
    );
}

test "the walk steps out of a handler to the interrupted pc and on up its callers" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try build(&list.writer);
    // Exception frame at 0x200 (interrupted in the leaf, its lr pointing
    // into the caller), then the caller's pushed r4 and lr at 0x220.
    const words = [_]u32{ 1, 2, 3, 4, 0xC, 0x1021, 0x1004, 0x0100_0000, 0x44, 0x1035 };
    var registers = test_stopped(0x1044);
    registers[13] = 0x200;
    registers[14] = 0xFFFF_FFF9;
    var pcs: [test_unwind.limits.frames]test_unwind.Frame = undefined;
    const count = test_unwind.walk(list.written(), registers, 0, Memory{ .base = 0x200, .words = &words }, &pcs);
    const exact = true;
    try expectFrames(
        &.{
            .{ .pc = 0x1044, .exact = exact },
            .{ .pc = 0x1004, .exact = exact },
            .{ .pc = 0x1020 },
            .{ .pc = 0x1034 },
        },
        pcs[0..count],
    );
}

test {
    _ = exception;
}
