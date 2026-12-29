//! Thread names for `--trace-rtos` (RA8EMU-223).
//!
//! The `_tx_*` ABI keeps `CHAR *tx_thread_name` at byte 40 of a TX_THREAD on the
//! Cortex-M85 and Cortex-M33 GNU ports. Ten words come first (id, run
//! count, stack pointer, stack start, stack end, stack size, time slice,
//! new time slice, ready next, ready previous), and TX_THREAD_EXTENSION_0,
//! which sits between them and the name, is empty on both ports. Taken from
//! Matches the `fw_rtos` (`TX_THREAD`) control-block layout on Cortex-M.
//!
//! This file only knows the layout. Whatever reads target memory is passed
//! in, so the lookup needs nothing from the core.
const std = @import("std");

const tcb = @import("tcb.zig");

/// Default byte offset of `tx_thread_name` in a Cortex-M `TX_THREAD`.
const name_offset: u32 = tcb.defaults.name;

/// The most of a name that is read; a longer one is shown cut short.
pub const longest = 32;

/// The name of the thread whose control block is at `thread` using default
/// `TX_THREAD` offsets. Prefer `nameAt` when a DWARF `tcb.Layout` is known.
pub fn name(memory: anytype, thread: u32, buffer: *[longest]u8) ?[]const u8 {
    return nameAt(memory, thread, name_offset, buffer);
}

/// The name of the thread whose control block is at `thread`, reading the
/// `tx_thread_name` pointer at `thread +% offset` through `memory`.
pub fn nameAt(memory: anytype, thread: u32, offset: u32, buffer: *[longest]u8) ?[]const u8 {
    var word: [4]u8 = undefined;
    if (!memory.read(thread +% offset, &word)) return null;
    const at = std.mem.readInt(u32, &word, .little);
    if (at == 0) return null;
    var count: usize = 0;
    while (count < longest) : (count += 1) {
        if (!memory.read(at +% @as(u32, @intCast(count)), buffer[count .. count + 1])) return null;
        const byte = buffer[count];
        if (byte == 0) break;
        if (byte < 0x20 or byte > 0x7E) return null;
    }
    if (count == 0) return null;
    return buffer[0..count];
}

/// Memory that reads nothing: the trace without names.
pub const none = struct {
    pub fn read(_: @This(), _: u32, _: []u8) bool {
        return false;
    }
}{};

const test_self = @This();

const test_names = test_self;

/// A slice of target memory starting at `base`; anything outside it fails.
const Window = struct {
    base: u32,
    bytes: []const u8,

    pub fn read(self: Window, address: u32, into: []u8) bool {
        if (address < self.base) return false;
        const at = address - self.base;
        if (at + into.len > self.bytes.len) return false;
        @memcpy(into, self.bytes[at .. at + into.len]);
        return true;
    }
};

fn test_block(name_at: u32) [64]u8 {
    var bytes = @as([64]u8, @splat(0));
    std.mem.writeInt(u32, bytes[test_names.name_offset..][0..4], name_at, .little);
    return bytes;
}

test "the name is the string the pointer at byte 40 names" {
    var bytes = test_block(0x1000 + 48);
    @memcpy(bytes[48..56], "thread a");
    var buffer: [test_names.longest]u8 = undefined;
    const got = test_names.name(Window{ .base = 0x1000, .bytes = &bytes }, 0x1000, &buffer);
    try std.testing.expectEqualStrings("thread a", got.?);
}

test "a zero pointer, an unreadable block and an empty name give no name" {
    var buffer: [test_names.longest]u8 = undefined;
    const zero = test_block(0);
    try std.testing.expect(test_names.name(Window{ .base = 0x1000, .bytes = &zero }, 0x1000, &buffer) == null);
    try std.testing.expect(test_names.name(Window{ .base = 0x1000, .bytes = &zero }, 0x2000, &buffer) == null);
    const empty = test_block(0x1000 + 48);
    try std.testing.expect(test_names.name(Window{ .base = 0x1000, .bytes = &empty }, 0x1000, &buffer) == null);
    try std.testing.expect(test_names.name(test_names.none, 0x1000, &buffer) == null);
}

test "bytes that are not text give no name, a long name is cut short" {
    var buffer: [test_names.longest]u8 = undefined;
    var junk = test_block(0x1000 + 48);
    junk[48] = 0xFF;
    try std.testing.expect(test_names.name(Window{ .base = 0x1000, .bytes = &junk }, 0x1000, &buffer) == null);
    var long = @as([96]u8, @splat('x'));
    @memset(long[0..48], 0);
    std.mem.writeInt(u32, long[test_names.name_offset..][0..4], 0x1000 + 48, .little);
    const got = test_names.name(Window{ .base = 0x1000, .bytes = &long }, 0x1000, &buffer);
    try std.testing.expectEqual(@as(usize, test_names.longest), got.?.len);
}

test "nameAt reads tx_thread_name from a DWARF-shifted TCB offset" {
    var bytes: [96]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[56..60], 0x1000 + 64, .little);
    @memcpy(bytes[64..71], "shifted");
    var buffer: [test_names.longest]u8 = undefined;
    const got = test_names.nameAt(Window{ .base = 0x1000, .bytes = &bytes }, 0x1000, 56, &buffer);
    try std.testing.expectEqualStrings("shifted", got.?);
}
