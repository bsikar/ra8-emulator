//! NVIC firmware commands over the core's backing register state.
//! Arm DDI0553B.y D1.2.183–187: word-only ISER/ISPR W1S and ICER/ICPR
//! W1C, sharing state across Security views and masking NS by ITNS.
const std = @import("std");

const alias = @import("../../periph/scs_alias.zig");
const bus = @import("bus.zig");
const latency = @import("exception/latency.zig");
const memmap = @import("../memmap.zig");
const nvic = @import("../../periph/nvic/nvic.zig");
const scs_mod = @import("../machine/scs.zig");

const chip_root = @import("../../root.zig");
const ram = @import("exception/test_ram.zig");

const span: u32 = 0x40;
const Command = struct { state: u32, word: u32, clear: bool };

fn command(address: u32) ?Command {
    for ([_]u32{ memmap.nvic.iser, memmap.nvic.icer, memmap.nvic.ispr, memmap.nvic.icpr }) |base| {
        if (address < base or address - base >= span) continue;
        const clear = base == memmap.nvic.icer or base == memmap.nvic.icpr;
        const word = (address - base) / 4;
        return .{ .state = (if (clear) base - 0x80 else base) + word * 4, .word = word, .clear = clear };
    }
    return null;
}

/// Whether a debugger range intersects a command register array.
pub fn touches(address: u32, len: usize) bool {
    if (len == 0) return false;
    const end = @as(u64, address) + len;
    for ([_]u32{ 0, alias.offset }) |offset| {
        for ([_]u32{ memmap.nvic.iser, memmap.nvic.icer, memmap.nvic.ispr, memmap.nvic.icpr }) |base| {
            const first = @as(u64, base) + offset;
            if (address < first + span and end > first) return true;
        }
    }
    return false;
}

pub fn covers(address: u32) bool {
    const at = if (address >= alias.scs_ns.first and address <= alias.scs_ns.last) address - alias.offset else address;
    return command(at) != null;
}

fn view(address: u32, secure: bool) ?alias.Target {
    return switch (alias.route(address, secure)) {
        .register => |target| target,
        .outside, .res0 => null,
    };
}

fn mask(memory: bus.Bus, target: alias.Target, word: u32, irq_lines: u16) bus.Error!u32 {
    const implemented = scs_mod.wordIrqMaskOf(irq_lines, word);
    if (implemented == 0) return 0;
    if (target.view == .secure) return implemented;
    return (try memory.readWord(nvic.itns.base + word * 4)) & implemented;
}

/// Narrow and unaligned command accesses are UNPREDICTABLE in the ARM;
/// this emulator refuses them without changing state.
fn width(address: u32, len: usize) bus.Error!void {
    if (len != 4 or address & 3 != 0) return error.Unmapped;
}

pub fn read(memory: bus.Bus, address: u32, secure: bool, into: []u8) bus.Error!void {
    return readFor(memory, address, secure, nvic.irq_lines, into);
}

pub fn readFor(memory: bus.Bus, address: u32, secure: bool, irq_lines: u16, into: []u8) bus.Error!void {
    const target = view(address, secure) orelse return @memset(into, 0);
    try width(address, into.len);
    const cmd = command(target.address) orelse return error.Unmapped;
    const allowed = try mask(memory, target, cmd.word, irq_lines);
    const value = if (allowed == 0) 0 else (try memory.readWord(cmd.state)) & allowed;
    std.mem.writeInt(u32, into[0..4], value, .little);
}

pub fn write(memory: bus.Bus, address: u32, secure: bool, bytes: []const u8) bus.Error!void {
    return writeFor(memory, address, secure, nvic.irq_lines, bytes);
}

pub fn writeFor(memory: bus.Bus, address: u32, secure: bool, irq_lines: u16, bytes: []const u8) bus.Error!void {
    return writeTracked(memory, address, secure, irq_lines, bytes, null, 0);
}

/// Write an NVIC command register and record ISPR/ICPR pending cycle timestamps
/// into `stamps` when provided.
pub fn writeTracked(
    memory: bus.Bus,
    address: u32,
    secure: bool,
    irq_lines: u16,
    bytes: []const u8,
    stamps: ?*latency.PendingStamps,
    cycle: u64,
) bus.Error!void {
    const target = view(address, secure) orelse return;
    try width(address, bytes.len);
    const cmd = command(target.address) orelse return error.Unmapped;
    const bits = std.mem.readInt(u32, bytes[0..4], .little) & (try mask(memory, target, cmd.word, irq_lines));
    if (bits == 0) return;
    const old = try memory.readWord(cmd.state);
    try memory.writeWord(cmd.state, if (cmd.clear) old & ~bits else old | bits);
    if (stamps) |tracker| {
        const is_pending = target.address >= memmap.nvic.ispr and target.address - memmap.nvic.ispr < span;
        const is_clear_pending = target.address >= memmap.nvic.icpr and target.address - memmap.nvic.icpr < span;
        if (is_pending or is_clear_pending) {
            applyPendingBits(tracker, cmd.word, bits, is_clear_pending, cycle);
        }
    }
}

/// Observe a 32-bit bus write or latch to ISPR, ICPR, or ICSR (including the
/// Non-secure SCS alias) and update pending cycle timestamps in `stamps`.
pub fn notePendingWrite(stamps: *latency.PendingStamps, address: u32, value: u32, cycle: u64) void {
    if (value == 0) return;
    const at = if (address >= alias.scs_ns.first and address <= alias.scs_ns.last)
        address - alias.offset
    else
        address;
    if (at >= memmap.nvic.ispr and at - memmap.nvic.ispr < span) {
        applyPendingBits(stamps, (at - memmap.nvic.ispr) / 4, value, false, cycle);
        return;
    }
    if (at >= memmap.nvic.icpr and at - memmap.nvic.icpr < span) {
        applyPendingBits(stamps, (at - memmap.nvic.icpr) / 4, value, true, cycle);
        return;
    }
    if (at == memmap.scb.icsr) noteIcsrWrite(stamps, value, cycle);
}

fn noteIcsrWrite(stamps: *latency.PendingStamps, value: u32, cycle: u64) void {
    if (value & (1 << 31) != 0) stamps.note(2, cycle);
    if (value & (1 << 28) != 0) stamps.note(14, cycle);
    if (value & (1 << 27) != 0) stamps.clear(14);
    if (value & (1 << 26) != 0) stamps.note(15, cycle);
    if (value & (1 << 25) != 0) stamps.clear(15);
}

fn applyPendingBits(stamps: *latency.PendingStamps, word: u32, bits: u32, clear: bool, cycle: u64) void {
    var remaining = bits;
    while (remaining != 0) {
        const bit: u32 = @ctz(remaining);
        remaining &= remaining - 1;
        const exc_num = 16 + word * 32 + bit;
        if (exc_num <= std.math.maxInt(u9)) {
            const number: u9 = @intCast(exc_num);
            if (clear) {
                stamps.clear(number);
            } else {
                stamps.note(number, cycle);
            }
        }
    }
}

// --- tests ---

const regs = @This();

const map = chip_root.core.memmap;

const test_offset = chip_root.periph.scs_alias.offset;

fn test_read(memory: *ram.Ram, address: u32, secure: bool) !u32 {
    var bytes: [4]u8 = undefined;
    try regs.read(memory.view(), address, secure, &bytes);
    return std.mem.readInt(u32, &bytes, .little);
}

fn test_write(memory: *ram.Ram, address: u32, secure: bool, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try regs.write(memory.view(), address, secure, &bytes);
}

test "all implemented words accumulate sets, ignore zeros and read clear aliases as state" {
    var memory: ram.Ram = .{};
    for ([_]u32{ map.nvic.iser, map.nvic.ispr }) |base| {
        for (0..3) |word| {
            const address = base + @as(u32, @intCast(word)) * 4;
            try test_write(&memory, address, true, 1);
            try test_write(&memory, address, true, 4);
            try test_write(&memory, address, true, 0);
            try std.testing.expectEqual(@as(u32, 5), try test_read(&memory, address + 0x80, true));
            try test_write(&memory, address + 0x80, true, 1);
            try test_write(&memory, address + 0x80, true, 0);
            try std.testing.expectEqual(@as(u32, 4), try test_read(&memory, address, true));
        }
    }
}

test "NS alias shares state and masks both set and clear commands by ITNS" {
    var memory: ram.Ram = .{};
    memory.putWord(0xE000_E380, 6); // lines 1 and 2 target Non-secure
    for ([_]u32{ map.nvic.iser, map.nvic.ispr }) |address| {
        try test_write(&memory, address, true, 1);
        try test_write(&memory, address + test_offset, true, 0xF);
        try std.testing.expectEqual(@as(u32, 7), try test_read(&memory, address, true));
        try std.testing.expectEqual(@as(u32, 6), try test_read(&memory, address + test_offset, true));
        try std.testing.expectEqual(@as(u32, 6), try test_read(&memory, address, false));
        try test_write(&memory, address + 0x80 + test_offset, true, 3);
        try std.testing.expectEqual(@as(u32, 5), try test_read(&memory, address, true));
        try test_write(&memory, address + 0x80, false, 5);
        try std.testing.expectEqual(@as(u32, 1), try test_read(&memory, address, true));
        try std.testing.expectEqual(@as(u32, 0), try test_read(&memory, address + test_offset, false));
        try test_write(&memory, address + test_offset, false, 6);
        try std.testing.expectEqual(@as(u32, 1), try test_read(&memory, address, true));
    }
}

test "unimplemented IRQ words are RES0 and narrow or unaligned commands are refused atomically" {
    var memory: ram.Ram = .{};
    for ([_]u32{ map.nvic.iser, map.nvic.icer, map.nvic.ispr, map.nvic.icpr }) |base| {
        try test_write(&memory, base + 12, true, 0xFFFF_FFFF);
        try std.testing.expectEqual(@as(u32, 0), try test_read(&memory, base + 12, true));
        var bytes = [_]u8{ 1, 2, 3, 4 };
        memory.putWord(base, 0xA5A5_A5A5);
        for ([_]usize{ 1, 2 }) |len| {
            try std.testing.expectError(error.Unmapped, regs.write(memory.view(), base, true, bytes[0..len]));
            try std.testing.expectError(error.Unmapped, regs.read(memory.view(), base, true, bytes[0..len]));
        }
        try std.testing.expectError(error.Unmapped, regs.write(memory.view(), base + 1, true, &bytes));
        try std.testing.expectError(error.Unmapped, regs.read(memory.view(), base + 1, true, &bytes));
        try std.testing.expectEqual(@as(u32, 0xA5A5_A5A5), memory.word(base));
    }
    try std.testing.expect(!regs.covers(map.nvic.iser - 1));
    try std.testing.expect(!regs.covers(map.nvic.ipr));
}

test "writeTracked and notePendingWrite record and clear ISPR, ICPR, and ICSR pending timestamps" {
    var memory: ram.Ram = .{};
    var stamps: latency.PendingStamps = .{};
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, (1 << 3) | (1 << 7), .little);
    try regs.writeTracked(memory.view(), map.nvic.ispr, true, nvic.irq_lines, &bytes, &stamps, 42);
    try std.testing.expectEqual(@as(?u64, 42), stamps.peek(16 + 3));
    try std.testing.expectEqual(@as(?u64, 42), stamps.peek(16 + 7));

    std.mem.writeInt(u32, &bytes, 1 << 3, .little);
    try regs.writeTracked(memory.view(), map.nvic.icpr, true, nvic.irq_lines, &bytes, &stamps, 50);
    try std.testing.expectEqual(@as(?u64, null), stamps.peek(16 + 3));
    try std.testing.expectEqual(@as(?u64, 42), stamps.peek(16 + 7));

    regs.notePendingWrite(&stamps, map.scb.icsr, (1 << 28) | (1 << 26), 99);
    try std.testing.expectEqual(@as(?u64, 99), stamps.peek(14));
    try std.testing.expectEqual(@as(?u64, 99), stamps.peek(15));
    regs.notePendingWrite(&stamps, map.scb.icsr, 1 << 27, 105);
    try std.testing.expectEqual(@as(?u64, null), stamps.peek(14));
}
