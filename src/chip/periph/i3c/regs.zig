//! The I3C channel's register window, and what an access of each width names
//! inside it.
//!
//! Split out of `src/chip/periph/i3c/i3c.zig`, which owns the transfer machine, the
//! device registry and the counters. This file owns the access rule alone.
//!
//! EVERY REGISTER IN THIS WINDOW IS A WORD (HUM Ch 40, ra8_hal/regs/i3c.zig): the
//! condition request at +0x140, the data port at +0x158, the bus status at
//! +0x1D0, the transfer status at +0x1E0, the bus-condition status at +0x210.
//! `i3c.zig` switched on the exact byte offset of an access and ignored its
//! width, and indexed its shadow by `offset / 4`, so a narrow access anywhere
//! inside a register was answered by, and landed on, the whole word. Three
//! things followed, all of them wrong on silicon.
//!
//! A NARROW READ ANSWERED THE WRONG LANE. A byte read of BST+1, which is how
//! a driver tests TENDF on its own, was served the whole status word cut to
//! its low byte: the START, STOP and NACK flags answering in place of the
//! transfer-end flag it asked for.
//!
//! A NARROW STORE OVERWROTE THE LANES IT DID NOT NAME. A byte store into the
//! third byte of a configuration register put its value at the bottom of the
//! word and cleared everything above it, so a driver writing one field of a
//! register it had already programmed lost the rest.
//!
//! AND AN ACK CLEARED FLAGS IT NEVER NAMED. BST is write-0-to-clear, so the
//! model ANDs the written value into it. A byte store carries zeros in the
//! twenty-four bits above the lane it names, and those zeros cleared TENDF at
//! b8, ALF at b16 and TODF at b20: a handler acknowledging the START
//! condition with a byte store wiped the transfer-end and arbitration-lost
//! flags on its way past, and the driver waiting on TENDF waited forever.
//!
//! The rule now is the bus's, the same one `src/chip/periph/lanes.zig` already
//! serves the PORT, SCI, ELC, ICU and DMAC windows: a read is served from the
//! word the access lands in and cut to the lanes it names, a narrow store is
//! merged into that word so the lanes it does not name keep what they had,
//! and a write-0-to-clear register is cleared only in the lanes the store
//! actually named.
const std = @import("std");

const flag = @import("flags.zig");
const lanes = @import("../lanes.zig");

const chip_root = @import("../../root.zig");

/// Whether a window-relative offset is one this block answers.
pub fn inside(offset: u32) bool {
    return offset < flag.win_span;
}

/// Where one bus access lands: the word it is served from, the byte of that
/// word it starts at, and how wide it is.
pub const Access = struct {
    word: u32,
    at: u32,
    width: u3,

    pub fn of(offset: u32, width: u3) Access {
        return .{ .word = lanes.word(offset), .at = lanes.lane(offset), .width = width };
    }

    /// The index of this access's word in a shadow held word by word.
    pub fn index(self: Access) usize {
        return self.word / 4;
    }

    /// The bits of the word this access names.
    pub fn mask(self: Access) u32 {
        return lanes.named(self.at, self.width);
    }

    /// Whether this access names byte `byte` of its word.
    pub fn names(self: Access, byte: u2) bool {
        const shift: u5 = @as(u5, byte) * 8;
        return self.mask() & (@as(u32, 0xFF) << shift) != 0;
    }

    /// What a read of this access answers, out of the whole word.
    pub fn cut(self: Access, value: u32) u32 {
        return lanes.part(value, self.at, self.width);
    }

    /// `value` folded into `current`, leaving the lanes this access does not
    /// name exactly where they were.
    pub fn fold(self: Access, current: u32, value: u32) u32 {
        return lanes.merge(current, self.at, self.width, value);
    }

    /// The mask a write-0-to-clear register is ANDed with for this store: the
    /// written zeros inside the lanes it names, ones everywhere else.
    pub fn clearing(self: Access, value: u32) u32 {
        return lanes.merge(~@as(u32, 0), self.at, self.width, value);
    }

    /// The data port moves one byte per access and that byte rides the low
    /// lane of the word, so an access that does not reach byte 0 is not a
    /// transfer: it reads zero and pushes nothing.
    pub fn carriesData(self: Access) bool {
        return self.names(0);
    }

    /// The byte a store hands the data port.
    pub fn dataByte(value: u32) u8 {
        return @truncate(value);
    }
};

const bus = chip_root.periph.riic.bus;

const test_flag = chip_root.periph.i3c.flags;

const i3c = chip_root.periph.i3c;

const regs = @This();

fn test_at(offset: u32, width: u3) regs.Access {
    return regs.Access.of(offset, width);
}

/// Read `width` bytes from the live block, the way the bus asks for them.
fn readAt(unit: *i3c.I3c, offset: u32, width: u3) u32 {
    return unit.read(test_flag.win_base +% offset, width);
}

fn writeAt(unit: *i3c.I3c, offset: u32, width: u3, value: u32) void {
    unit.write(test_flag.win_base +% offset, width, value);
}

test "an access knows the word it lands in and the lane it starts at" {
    const byte1 = test_at(test_flag.reg.bst + 1, 1);
    try std.testing.expectEqual(test_flag.reg.bst, byte1.word);
    try std.testing.expectEqual(@as(u32, 1), byte1.at);
    try std.testing.expectEqual(test_flag.reg.bst / 4, byte1.index());
    try std.testing.expectEqual(@as(u32, 0x0000_FF00), byte1.mask());
    try std.testing.expect(byte1.names(1));
    try std.testing.expect(!byte1.names(0));
}

test "a word access names every lane and a halfword names two" {
    try std.testing.expectEqual(~@as(u32, 0), test_at(test_flag.reg.bst, 4).mask());
    try std.testing.expectEqual(@as(u32, 0x0000_FFFF), test_at(test_flag.reg.bst, 2).mask());
    try std.testing.expectEqual(@as(u32, 0xFFFF_0000), test_at(test_flag.reg.bst + 2, 2).mask());
}

test "a read is cut to the lanes it names" {
    const high = test_at(test_flag.reg.bst + 2, 1);
    try std.testing.expectEqual(@as(u32, 0x0001), high.cut(0x0001_0000));
    try std.testing.expectEqual(@as(u32, 0xAA), test_at(test_flag.reg.bst + 3, 1).cut(0xAABB_CCDD));
    try std.testing.expectEqual(@as(u32, 0xAABB_CCDD), test_at(test_flag.reg.bst, 4).cut(0xAABB_CCDD));
}

test "a narrow store leaves the lanes it does not name" {
    const lane2 = test_at(test_flag.reg.msdvad + 2, 1);
    try std.testing.expectEqual(@as(u32, 0xAA99_CCDD), lane2.fold(0xAABB_CCDD, 0x99));
}

test "a clearing store carries ones outside the lanes it named" {
    // A byte ack at lane 0 writing zero clears only the bottom eight bits.
    try std.testing.expectEqual(@as(u32, 0xFFFF_FF00), test_at(test_flag.reg.bst, 1).clearing(0x00));
    // The same store one lane up.
    try std.testing.expectEqual(@as(u32, 0xFFFF_00FF), test_at(test_flag.reg.bst + 1, 1).clearing(0x00));
    // A word store names everything, so it is the value itself.
    try std.testing.expectEqual(@as(u32, 0x0000_0001), test_at(test_flag.reg.bst, 4).clearing(0x0000_0001));
}

test "only an access reaching the low lane moves a data byte" {
    try std.testing.expect(test_at(test_flag.reg.ntdtbp0, 1).carriesData());
    try std.testing.expect(test_at(test_flag.reg.ntdtbp0, 4).carriesData());
    try std.testing.expect(!test_at(test_flag.reg.ntdtbp0 + 1, 1).carriesData());
    try std.testing.expect(!test_at(test_flag.reg.ntdtbp0 + 2, 2).carriesData());
}

test "an offset past the window is not this block's" {
    try std.testing.expect(regs.inside(test_flag.win_span - 1));
    try std.testing.expect(!regs.inside(test_flag.win_span));
}

test "a byte read of BST lane 1 answers TENDF, not the low byte" {
    var unit = i3c.I3c{};
    unit.bst = test_flag.bst.stcnddf | test_flag.bst.tendf;
    // Lane 0 carries the condition flags, lane 1 carries TENDF at b8.
    try std.testing.expectEqual(test_flag.bst.stcnddf, readAt(&unit, test_flag.reg.bst, 1));
    try std.testing.expectEqual(@as(u32, 1), readAt(&unit, test_flag.reg.bst + 1, 1));
    // And the halfword read that spans both answers both.
    try std.testing.expectEqual(
        test_flag.bst.stcnddf | test_flag.bst.tendf,
        readAt(&unit, test_flag.reg.bst, 2),
    );
}

test "a byte ack of the START flag leaves the flags in the lanes above it" {
    var unit = i3c.I3c{};
    unit.bst = test_flag.bst.stcnddf | test_flag.bst.tendf | test_flag.bst.alf | test_flag.bst.todf;
    // The handler acknowledges STCNDDF alone: write-0-to-clear, byte wide.
    writeAt(&unit, test_flag.reg.bst, 1, ~test_flag.bst.stcnddf & 0xFF);
    try std.testing.expectEqual(
        test_flag.bst.tendf | test_flag.bst.alf | test_flag.bst.todf,
        unit.bst,
    );
}

test "a byte ack one lane up clears only TENDF" {
    var unit = i3c.I3c{};
    unit.bst = test_flag.bst.stcnddf | test_flag.bst.tendf | test_flag.bst.alf;
    writeAt(&unit, test_flag.reg.bst + 1, 1, 0x00);
    try std.testing.expectEqual(test_flag.bst.stcnddf | test_flag.bst.alf, unit.bst);
}

test "a word ack still clears every flag it writes zero at" {
    var unit = i3c.I3c{};
    unit.bst = test_flag.bst.stcnddf | test_flag.bst.tendf | test_flag.bst.alf;
    writeAt(&unit, test_flag.reg.bst, 4, test_flag.bst.alf);
    try std.testing.expectEqual(test_flag.bst.alf, unit.bst);
}

test "a narrow store into a shadowed register keeps the rest of the word" {
    var unit = i3c.I3c{};
    const spare: u32 = 0x100; // a configuration word this model only reflects
    writeAt(&unit, spare, 4, 0xAABB_CCDD);
    writeAt(&unit, spare + 2, 1, 0x11);
    try std.testing.expectEqual(@as(u32, 0xAA11_CCDD), readAt(&unit, spare, 4));
    try std.testing.expectEqual(@as(u32, 0x11), readAt(&unit, spare + 2, 1));
    try std.testing.expectEqual(@as(u32, 0xAA11), readAt(&unit, spare + 2, 2));
}

test "a byte store of the START request still opens a transaction" {
    var unit = i3c.I3c{};
    writeAt(&unit, test_flag.reg.cndctl, 1, test_flag.cndctl.stcnd);
    try std.testing.expectEqual(test_flag.bst.stcnddf, unit.bst & test_flag.bst.stcnddf);
    try std.testing.expectEqual(@as(u32, 0), readAt(&unit, test_flag.reg.bcst, 1));
}

test "the data port serves its byte on the low lane and nowhere else" {
    var unit = i3c.I3c{};
    var part = Echo{ .reply = &[_]u8{ 0x5A, 0xA5 } };
    try unit.attachDevice(part.device(0x38));
    writeAt(&unit, test_flag.reg.cndctl, 1, test_flag.cndctl.stcnd);
    writeAt(&unit, test_flag.reg.ntdtbp0, 1, (0x38 << 1) | 1);
    _ = readAt(&unit, test_flag.reg.ntdtbp0, 1); // the priming read
    // A read that never reaches byte 0 takes nothing off the line.
    try std.testing.expectEqual(@as(u32, 0), readAt(&unit, test_flag.reg.ntdtbp0 + 2, 1));
    try std.testing.expectEqual(@as(u32, 0x5A), readAt(&unit, test_flag.reg.ntdtbp0, 1));
    try std.testing.expectEqual(@as(u32, 0xA5), readAt(&unit, test_flag.reg.ntdtbp0, 1));
}

/// A part that answers with a fixed reply and remembers what it was told.
const Echo = struct {
    reply: []const u8 = &[_]u8{},
    heard: [8]u8 = @splat(0),
    heard_len: usize = 0,

    fn write(context: *anyopaque, byte: u8) void {
        const self: *Echo = @ptrCast(@alignCast(context));
        if (self.heard_len < self.heard.len) {
            self.heard[self.heard_len] = byte;
            self.heard_len += 1;
        }
    }

    fn read(context: *anyopaque, into: []u8) usize {
        const self: *Echo = @ptrCast(@alignCast(context));
        const served = @min(into.len, self.reply.len);
        for (into[0..served], self.reply[0..served]) |*slot, byte| {
            slot.* = byte;
        }
        return served;
    }

    fn ended(context: *anyopaque) void {
        _ = context;
    }

    fn device(self: *Echo, address: u7) bus.Device {
        return .{
            .address = address,
            .context = self,
            .writeFn = write,
            .readFn = read,
            .stopFn = ended,
        };
    }
};
