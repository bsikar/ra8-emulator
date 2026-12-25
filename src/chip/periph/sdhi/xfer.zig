//! The data phase behind SD_BUF0: one 512-byte block at a time, a word per
//! FIFO access.
//!
//! Its own file for the reason dmac/xfer.zig and dtc/xfer.zig are: the
//! window in sdhi.zig owns registers, flags and what a command means, and
//! this owns the block being served or filled and where the transfer has
//! got to. Neither has to carry the other.
const std = @import("std");

const sd_line = @import("line.zig");

pub const words_per_block = sd_line.block_bytes / 4;

/// Which direction the phase runs in, if one is in flight at all.
pub const Phase = enum { none, read, write };

/// One word out of the staged block, and whether that word finished it.
pub const Word = struct {
    value: u32,
    done: bool,
};

pub const Transfer = struct {
    phase: Phase = .none,
    stage: [sd_line.block_bytes]u8 = @splat(0),
    word_idx: u32 = 0,
    lba: u32 = 0,
    blocks_left: u32 = 0,

    /// Arm a phase at `lba` for `blocks` blocks. A count of zero is one
    /// block, which is what dev does and what a driver that forgot
    /// SD_SECCNT means.
    pub fn arm(self: *Transfer, phase: Phase, lba: u32, blocks: u32) void {
        self.phase = phase;
        self.lba = lba;
        self.blocks_left = @max(blocks, 1);
        self.word_idx = 0;
        @memset(&self.stage, 0);
    }

    pub fn stop(self: *Transfer) void {
        self.phase = .none;
        self.word_idx = 0;
        self.blocks_left = 0;
    }

    /// One word out of the staged block.
    pub fn pop(self: *Transfer) Word {
        if (self.word_idx >= words_per_block) return .{ .value = 0, .done = true };
        const base = self.word_idx * 4;
        const value = std.mem.readInt(u32, self.stage[base..][0..4], .little);
        self.word_idx += 1;
        return .{ .value = value, .done = self.word_idx == words_per_block };
    }

    /// One word into the staged block. True when that word filled it.
    pub fn push(self: *Transfer, value: u32) bool {
        if (self.word_idx >= words_per_block) return true;
        const base = self.word_idx * 4;
        std.mem.writeInt(u32, self.stage[base..][0..4], value, .little);
        self.word_idx += 1;
        return self.word_idx == words_per_block;
    }

    pub const Step = enum { next, done, wrapped };

    /// A block finished. Moves to the next LBA without wrapping past u32 max.
    pub fn step(self: *Transfer) Step {
        if (self.blocks_left > 0) self.blocks_left -= 1;
        self.word_idx = 0;
        if (self.blocks_left > 0) {
            self.lba = std.math.add(u32, self.lba, 1) catch {
                self.stop();
                return .wrapped;
            };
            return .next;
        }
        self.phase = .none;
        return .done;
    }

    /// A block finished. A multi-block transfer moves to the next address
    /// and says so; the last one (or LBA wraparound) ends the phase.
    pub fn advance(self: *Transfer) bool {
        return self.step() == .next;
    }
};

const xfer = @This();

test "a fresh transfer has no phase in flight" {
    const data = xfer.Transfer{};
    try std.testing.expectEqual(xfer.Phase.none, data.phase);
    try std.testing.expectEqual(@as(u32, 0), data.blocks_left);
}

test "arming with a count of zero still moves one block" {
    var data = xfer.Transfer{};
    data.arm(.read, 9, 0);
    try std.testing.expectEqual(@as(u32, 1), data.blocks_left);
    try std.testing.expectEqual(@as(u32, 9), data.lba);
}

test "arming clears the staging buffer" {
    var data = xfer.Transfer{};
    _ = data.push(0xDEAD_BEEF);
    data.arm(.write, 0, 1);
    try std.testing.expectEqual(@as(u32, 0), data.pop().value);
}

test "a word comes back little endian, the way the bus wrote it" {
    var data = xfer.Transfer{};
    data.arm(.write, 0, 1);
    _ = data.push(0x1122_3344);
    data.word_idx = 0;
    try std.testing.expectEqual(@as(u32, 0x1122_3344), data.pop().value);
    try std.testing.expectEqual(@as(u8, 0x44), data.stage[0]);
}

test "the last word of a block says so" {
    var data = xfer.Transfer{};
    data.arm(.read, 0, 1);
    for (0..xfer.words_per_block - 1) |_| {
        try std.testing.expect(!data.pop().done);
    }
    try std.testing.expect(data.pop().done);
}

test "a filled block reports itself once" {
    var data = xfer.Transfer{};
    data.arm(.write, 0, 1);
    for (0..xfer.words_per_block - 1) |_| {
        try std.testing.expect(!data.push(0));
    }
    try std.testing.expect(data.push(0));
}

test "a multi block transfer moves to the next address" {
    var data = xfer.Transfer{};
    data.arm(.read, 40, 3);
    try std.testing.expect(data.advance());
    try std.testing.expectEqual(@as(u32, 41), data.lba);
    try std.testing.expectEqual(@as(u32, 0), data.word_idx);
    try std.testing.expectEqual(xfer.Phase.read, data.phase);
}

test "the last block ends the phase" {
    var data = xfer.Transfer{};
    data.arm(.write, 5, 1);
    try std.testing.expect(!data.advance());
    try std.testing.expectEqual(xfer.Phase.none, data.phase);
}

test "stop drops whatever was in flight" {
    var data = xfer.Transfer{};
    data.arm(.read, 5, 8);
    _ = data.pop();
    data.stop();
    try std.testing.expectEqual(xfer.Phase.none, data.phase);
    try std.testing.expectEqual(@as(u32, 0), data.blocks_left);
    try std.testing.expectEqual(@as(u32, 0), data.word_idx);
}

test "multi-block step refuses to wrap LBA past u32 max onto sector zero" {
    var data = xfer.Transfer{};
    data.arm(.write, std.math.maxInt(u32), 2);
    try std.testing.expectEqual(xfer.Transfer.Step.wrapped, data.step());
    try std.testing.expectEqual(xfer.Phase.none, data.phase);
    try std.testing.expectEqual(@as(u32, 0), data.blocks_left);
    try std.testing.expectEqual(std.math.maxInt(u32), data.lba);
}
