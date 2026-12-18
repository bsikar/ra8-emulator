//! How the debugger reads a range of guest memory (RA8EMU-938, RA8EMU-948).
//!
//! A peripheral window answers one register access of 1, 2 or 4 bytes, so a
//! debugger range that touches one goes through as naturally aligned pieces
//! of those widths. Each piece is peeked first, so a block that can show a
//! register without popping a FIFO or clearing a status bit does, and it is
//! read the way a load reads it only when its block keeps no peek. A range
//! that touches no window is one access, as it always was. NVIC command
//! register inspections assemble bytes from aligned words, since those
//! registers refuse narrow firmware accesses.
const std = @import("std");

const bus = @import("ra8_chip").core.cpu.bus;
const nvic_registers = @import("ra8_chip").core.cpu.board_bus.nvic_registers;
const registry = @import("ra8_chip").periph.registry;
const test_ra8_chip = @import("ra8_chip");

pub fn read(b: bus.Bus, address: u32, into: []u8) bus.Error!void {
    if (into.len == 0) return;
    const periph = b.touchesPeriph(address, into.len) orelse touchesWindow(address, into.len);
    if (!periph and !nvic_registers.touches(address, into.len)) return b.read(address, into);
    var done: usize = 0;
    while (done < into.len) {
        const at = address +% @as(u32, @truncate(done));
        if (nvic_registers.covers(at)) {
            // Debugger byte ranges do not issue narrow firmware commands.
            var word: [4]u8 = undefined;
            const aligned = at & ~@as(u32, 3);
            if (!b.peek(aligned, &word)) try b.read(aligned, &word);
            const within = at & 3;
            const count = @min(4 - within, into.len - done);
            @memcpy(into[done..][0..count], word[within..][0..count]);
            done += count;
            continue;
        }
        const part = into[done..][0..piece(at, into.len - done)];
        if (!b.peek(at, part)) try b.read(at, part);
        done += part.len;
    }
}

/// The widest naturally aligned access at `at` that fits in `left` bytes.
pub fn piece(at: u32, left: usize) usize {
    if (at % 4 == 0 and left >= 4) return 4;
    if (at % 2 == 0 and left >= 2) return 2;
    return 1;
}

/// Whether any byte of the range lands in the Secure peripheral window or
/// its Non-secure alias.
pub fn touchesWindow(address: u32, len: usize) bool {
    if (len == 0) return false;
    const first: u64 = address;
    const end = first + len;
    for ([_]u64{ registry.base, registry.ns_base }) |window| {
        if (first < window + registry.size and end > window) return true;
    }
    return false;
}

const test_self = @This();

const test_bus = test_ra8_chip.core.cpu.bus;
const debug_read = test_self;

/// A bus that logs each access and peeks from `peek_from` up.
const Probe = struct {
    reads: [16][2]u32 = undefined,
    read_count: usize = 0,
    peeks: [16][2]u32 = undefined,
    peek_count: usize = 0,
    peek_from: u32 = std.math.maxInt(u32),

    fn view(self: *Probe) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = Probe.read, .write = Probe.write, .peek = Probe.peek } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        self.reads[self.read_count] = .{ address, @intCast(into.len) };
        self.read_count += 1;
        @memset(into, 0x11);
    }

    fn write(_: *anyopaque, _: u32, _: []const u8) test_bus.Error!void {}

    fn peek(ctx: *anyopaque, address: u32, into: []u8) bool {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        if (address < self.peek_from) return false;
        self.peeks[self.peek_count] = .{ address, @intCast(into.len) };
        self.peek_count += 1;
        @memset(into, 0xAA);
        return true;
    }
};

test "a range clear of the peripheral windows is one access" {
    var probe: Probe = .{};
    var into: [16]u8 = undefined;
    try debug_read.read(probe.view(), 0x2200_0001, &into);
    try std.testing.expectEqual(@as(usize, 1), probe.read_count);
    try std.testing.expectEqual([2]u32{ 0x2200_0001, 16 }, probe.reads[0]);
}

test "a window range goes through as aligned word, half and byte pieces" {
    var probe: Probe = .{};
    var into: [9]u8 = undefined;
    try debug_read.read(probe.view(), 0x4020_2001, &into);
    const want = [_][2]u32{ .{ 0x4020_2001, 1 }, .{ 0x4020_2002, 2 }, .{ 0x4020_2004, 4 }, .{ 0x4020_2008, 2 } };
    try std.testing.expectEqual(want.len, probe.read_count);
    for (want, probe.reads[0..want.len]) |w, got| {
        try std.testing.expectEqual(w, got);
    }
}

test "a piece a block can peek is peeked, never read" {
    var probe: Probe = .{ .peek_from = 0x5020_2004 };
    var into: [8]u8 = undefined;
    try debug_read.read(probe.view(), 0x5020_2000, &into);
    try std.testing.expectEqual(@as(usize, 1), probe.read_count);
    try std.testing.expectEqual([2]u32{ 0x5020_2000, 4 }, probe.reads[0]);
    try std.testing.expectEqual(@as(usize, 1), probe.peek_count);
    try std.testing.expectEqual([2]u32{ 0x5020_2004, 4 }, probe.peeks[0]);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x11, 0x11, 0x11, 0xAA, 0xAA, 0xAA, 0xAA }, &into);
}

test "a range only touching a window's edge still splits" {
    try std.testing.expect(debug_read.touchesWindow(0x3FFF_FFFC, 8));
    try std.testing.expect(!debug_read.touchesWindow(0x3FFF_FFF8, 8));
    try std.testing.expect(debug_read.touchesWindow(0x5FFF_FFFF, 4));
    try std.testing.expect(!debug_read.touchesWindow(0x6000_0000, 4));
    try std.testing.expect(!debug_read.touchesWindow(0x4000_0000, 0));
}

test "debugger NVIC reads assemble multiple words and partial words through architectural views" {
    var store = try test_ra8_chip.core.cpu.memory.store.Store.init(null);
    defer store.deinit();
    var periph = test_ra8_chip.periph.registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: test_ra8_chip.core.cpu.board_bus.BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
    };
    const through = board.view();
    const iser: u32 = 0xE000_E100;
    for ([_]u32{ 0x1122_3344, 0xAABB_CCDD, 0x5566_7788 }, 0..) |value, index| {
        try through.writeWord(iser + @as(u32, @intCast(index * 4)), value);
    }
    var whole: [12]u8 = undefined;
    try debug_read.read(through, iser, &whole);
    try std.testing.expectEqualSlices(
        u8,
        &.{ 0x44, 0x33, 0x22, 0x11, 0xDD, 0xCC, 0xBB, 0xAA, 0x88, 0x77, 0x66, 0x55 },
        &whole,
    );
    var part: [6]u8 = undefined;
    try debug_read.read(through, iser + 1, &part);
    try std.testing.expectEqualSlices(u8, whole[1..7], &part);
    try through.writeWord(0xE000_E380, 0x00FF_0000);
    var ns: [3]u8 = undefined;
    try debug_read.read(through, iser + 0x20001, &ns);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0x22, 0 }, &ns);
    try std.testing.expectError(error.Unmapped, through.read(iser, part[0..1]));
}
