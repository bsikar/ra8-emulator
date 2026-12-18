//! Stepping out of a handler: from an EXC_RETURN back to the code the
//! exception interrupted.
//!
//! Entry stacked r0-r3, r12, lr, the interrupted pc and xPSR, eight words,
//! on whichever stack that code was using; EXC_RETURN says which, and how
//! big the frame was (DDI0553 B3.19):
//!
//!   [2] SPSEL  1 = the frame is on the Process stack, 0 = the Main stack
//!   [4] FTYPE  0 = s0-s15, FPSCR and one more word follow (18 words)
//!   [5] DCRS   0 = r4-r11 and the integrity signature sit below (10 words)
//!
//! xPSR bit 9 records the four bytes of padding entry added to align the
//! frame, so the interrupted sp is past the frame plus that pad. A handler
//! always runs on the Main stack, so a Main-stack frame starts at the CFA
//! the handler's own row gave; a Process-stack frame starts at PSP.
const std = @import("std");

pub const field = struct {
    pub const spsel: u32 = 1 << 2;
    pub const ftype: u32 = 1 << 4;
    pub const dcrs: u32 = 1 << 5;
};

pub const bytes = struct {
    pub const basic: u32 = 8 * 4;
    pub const extended: u32 = 26 * 4;
    pub const callee: u32 = 10 * 4;
    pub const pad: u32 = 4;
};

/// Bit 9 of the stacked xPSR: entry padded the frame by four bytes.
const xpsr_pad: u32 = 1 << 9;

/// Where each stacked word goes, by DWARF register number.
const slots = [_]usize{ 0, 1, 2, 3, 12, 14, 15 };

/// The interrupted code's registers. `registers` are the handler's caller
/// row with sp at the CFA; r4-r11 it already holds stay as they are.
pub fn interrupted(exc_return: u32, registers: [16]u32, psp: u32, memory: anytype) ![16]u32 {
    var frame = if (exc_return & field.spsel != 0) psp else registers[13];
    if (exc_return & field.dcrs == 0) frame +%= bytes.callee;
    var next = registers;
    for (slots, 0..) |register, index| {
        next[register] = try memory.readWord(frame +% @as(u32, @intCast(index * 4)));
    }
    const xpsr = try memory.readWord(frame +% 28);
    var size = if (exc_return & field.ftype == 0) bytes.extended else bytes.basic;
    if (xpsr & xpsr_pad != 0) size += bytes.pad;
    next[13] = frame +% size;
    next[15] &= ~@as(u32, 1);
    return next;
}

const test_self = @This();

const test_exception = test_self;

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

/// r0-r3, r12, lr, pc, xPSR as entry stacks them.
fn test_frame(xpsr: u32) [8]u32 {
    return .{ 1, 2, 3, 4, 0xC, 0x1021, 0x1005, xpsr };
}

fn test_handler(sp: u32) [16]u32 {
    var registers = std.mem.zeroes([16]u32);
    registers[4] = 0x99;
    registers[13] = sp;
    return registers;
}

test "a basic frame on the Main stack gives back the stacked registers" {
    const words = test_frame(0x0100_0000);
    const next = try test_exception.interrupted(
        0xFFFF_FFF9,
        test_handler(0x200),
        0,
        Memory{ .base = 0x200, .words = &words },
    );
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, next[0..4]);
    try std.testing.expectEqual(@as(u32, 0x99), next[4]);
    try std.testing.expectEqual(@as(u32, 0xC), next[12]);
    try std.testing.expectEqual(@as(u32, 0x220), next[13]);
    try std.testing.expectEqual(@as(u32, 0x1021), next[14]);
    try std.testing.expectEqual(@as(u32, 0x1004), next[15]);
}

test "the pad bit adds four bytes, and SPSEL reads the frame off PSP" {
    const words = test_frame(0x0100_0000 | test_exception.xpsr_pad);
    const memory = Memory{ .base = 0x300, .words = &words };
    const next = try test_exception.interrupted(0xFFFF_FFFD, test_handler(0x200), 0x300, memory);
    try std.testing.expectEqual(@as(u32, 0x324), next[13]);
    try std.testing.expectEqual(@as(u32, 1), next[0]);
}

test "an extended frame is 26 words, and DCRS clear skips the callee state below" {
    const words = test_frame(0x0100_0000);
    const extended = try test_exception.interrupted(
        0xFFFF_FFE9,
        test_handler(0x200),
        0,
        Memory{ .base = 0x200, .words = &words },
    );
    try std.testing.expectEqual(@as(u32, 0x200 + 104), extended[13]);
    const callee = try test_exception.interrupted(
        0xFFFF_FFD9,
        test_handler(0x200 - 40),
        0,
        Memory{ .base = 0x200, .words = &words },
    );
    try std.testing.expectEqual(@as(u32, 0x220), callee[13]);
    try std.testing.expectEqual(@as(u32, 0x1004), callee[15]);
}

test "a frame that cannot be read is an error" {
    const words = test_frame(0);
    const memory = Memory{ .base = 0x400, .words = &words };
    try std.testing.expectError(
        error.Unreadable,
        test_exception.interrupted(0xFFFF_FFF9, test_handler(0x200), 0, memory),
    );
}
