//! What one SD_BUF0 access comes to: the data-phase rules, kept apart from
//! the register window in sdhi.zig the way dtc/xfer.zig and dmac/xfer.zig sit
//! beside their blocks. The window owns registers, flags and counters; this
//! owns whether a word moves at all and what the card does with a finished
//! block.
//!
//! THE CARD CAN REFUSE A BLOCK. The card behind `sdhi_line.Line` answers false for a block
//! off the end of it, and both sides of the FIFO used to throw that answer
//! away: a read staged zeros and raised BRE over them, and a write dropped
//! the block, walked the address on and cleared BWE at the end of the count.
//! Either way a driver was told a transfer it never got had finished. A
//! refused block now ENDS the phase: the blocks that landed stay landed, the
//! buffer flag comes down, and the run says how many blocks were lost.
//!
//! NOT MODELLED AND NOT GUESSED: the card status bit a real part sets for an
//! address off its end. The response registers here carry what the command
//! itself answered; nothing invents an error code the rest of the model does
//! not carry, so the only sign of a lost block is the flag that never comes
//! up and the report line at the end of the run.
const sd_line = @import("line.zig");
const std = @import("std");
const xfer = @import("xfer.zig");

/// What an access did, in the window's terms.
pub const Outcome = enum {
    /// Narrower than the 32-bit port, so nothing moved.
    narrow,
    /// Nothing was armed behind the FIFO.
    starved,
    /// A word moved and the block it belongs to is still in flight.
    word,
    /// That word finished a block and the next one is in hand.
    block,
    /// That word finished the last block of the transfer.
    ended,
    /// The card refused the block, so the phase stopped where it stood.
    lost,
};

/// A word out of the FIFO, and what serving it came to.
pub const Read = struct {
    value: u32 = 0,
    outcome: Outcome,
};

/// Stage the block at the transfer's current address. A card that refuses it
/// stops the phase, so nothing is left armed over a block that never came.
pub fn load(transfer: *xfer.Transfer, disk: sd_line.Line) bool {
    if (disk.read(transfer.lba, &transfer.stage)) return true;
    transfer.stop();
    return false;
}

pub fn read(transfer: *xfer.Transfer, disk: sd_line.Line, width: u3) Read {
    if (width < 4) return .{ .outcome = .narrow };
    if (transfer.phase != .read) return .{ .outcome = .starved };
    const taken = transfer.pop();
    if (!taken.done) return .{ .value = taken.value, .outcome = .word };
    if (!transfer.advance()) return .{ .value = taken.value, .outcome = .ended };
    if (!load(transfer, disk)) return .{ .value = taken.value, .outcome = .lost };
    return .{ .value = taken.value, .outcome = .block };
}

pub fn write(transfer: *xfer.Transfer, disk: sd_line.Line, width: u3, value: u32) Outcome {
    if (width < 4) return .narrow;
    if (transfer.phase != .write) return .starved;
    if (!transfer.push(value)) return .word;
    if (!disk.write(transfer.lba, &transfer.stage)) {
        transfer.stop();
        return .lost;
    }
    if (transfer.advance()) return .block;
    return .ended;
}

const FakeCard = struct {
    max_read_lba: u32 = 1,
    max_write_lba: u32 = 1,
    writes: u32 = 0,
    last_written_lba: u32 = 0,
    last_first_word: u32 = 0,

    fn line(self: *FakeCard) sd_line.Line {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: sd_line.Line.VTable = .{
        .heldFn = heldFn,
        .canTransferFn = canTransferFn,
        .readFn = readFn,
        .writeFn = writeFn,
        .goIdleFn = noopFn,
        .powerUpFn = noopFn,
        .publishCidFn = trueFn,
        .takeAddressFn = trueFn,
        .selectFn = selectFn,
        .csdFn = csdFn,
    };

    fn heldFn(_: *const anyopaque) u32 {
        return 2;
    }
    fn canTransferFn(_: *const anyopaque) bool {
        return true;
    }
    fn readFn(ctx: *anyopaque, lba: u32, out: *sd_line.Block) bool {
        const self: *FakeCard = @ptrCast(@alignCast(ctx));
        if (lba > self.max_read_lba) return false;
        @memset(out, 0);
        std.mem.writeInt(u32, out[0..4], 0xA000_0000 | lba, .little);
        return true;
    }
    fn writeFn(ctx: *anyopaque, lba: u32, data: *const sd_line.Block) bool {
        const self: *FakeCard = @ptrCast(@alignCast(ctx));
        if (lba > self.max_write_lba) return false;
        self.writes += 1;
        self.last_written_lba = lba;
        self.last_first_word = std.mem.readInt(u32, data[0..4], .little);
        return true;
    }
    fn noopFn(_: *anyopaque) void {}
    fn trueFn(_: *anyopaque) bool {
        return true;
    }
    fn selectFn(_: *anyopaque, _: u16) void {}
    fn csdFn(_: *const anyopaque) [4]u32 {
        return .{ 0, 0, 0, 0 };
    }
};

test "sdhi fifo read handles narrow, starved, word, block, ended, and card-refused lost" {
    var card = FakeCard{ .max_read_lba = 1 };
    var t = xfer.Transfer{};
    try std.testing.expectEqual(Outcome.narrow, read(&t, card.line(), 2).outcome);
    try std.testing.expectEqual(Outcome.starved, read(&t, card.line(), 4).outcome);

    // 2-block read at LBA 0 -> block 0 succeeds, block 1 loads and finishes.
    t.arm(.read, 0, 2);
    try std.testing.expect(load(&t, card.line()));
    const first = read(&t, card.line(), 4);
    try std.testing.expectEqual(Outcome.word, first.outcome);
    try std.testing.expectEqual(@as(u32, 0xA000_0000), first.value);
    for (1..xfer.words_per_block - 1) |_| {
        try std.testing.expectEqual(Outcome.word, read(&t, card.line(), 4).outcome);
    }
    try std.testing.expectEqual(Outcome.block, read(&t, card.line(), 4).outcome);
    const second_first = read(&t, card.line(), 4);
    try std.testing.expectEqual(@as(u32, 0xA000_0001), second_first.value);
    for (1..xfer.words_per_block - 1) |_| {
        try std.testing.expectEqual(Outcome.word, read(&t, card.line(), 4).outcome);
    }
    try std.testing.expectEqual(Outcome.ended, read(&t, card.line(), 4).outcome);

    // 2-block read starting at LBA 1 -> LBA 2 is refused by card -> .lost stops phase.
    t.arm(.read, 1, 2);
    try std.testing.expect(load(&t, card.line()));
    for (0..xfer.words_per_block - 1) |_| {
        try std.testing.expectEqual(Outcome.word, read(&t, card.line(), 4).outcome);
    }
    try std.testing.expectEqual(Outcome.lost, read(&t, card.line(), 4).outcome);
    try std.testing.expectEqual(xfer.Phase.none, t.phase);
}

test "sdhi fifo write handles narrow, starved, word, block, ended, and card-refused lost" {
    var card = FakeCard{ .max_write_lba = 0 };
    var t = xfer.Transfer{};
    try std.testing.expectEqual(Outcome.narrow, write(&t, card.line(), 1, 0));
    try std.testing.expectEqual(Outcome.starved, write(&t, card.line(), 4, 0));

    // 2-block write at LBA 0: LBA 0 commits (.block), LBA 1 is refused (.lost).
    t.arm(.write, 0, 2);
    try std.testing.expectEqual(Outcome.word, write(&t, card.line(), 4, 0xDEAD_BEEF));
    for (1..xfer.words_per_block - 1) |_| {
        try std.testing.expectEqual(Outcome.word, write(&t, card.line(), 4, 0));
    }
    try std.testing.expectEqual(Outcome.block, write(&t, card.line(), 4, 0));
    try std.testing.expectEqual(@as(u32, 1), card.writes);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), card.last_first_word);

    for (0..xfer.words_per_block - 1) |_| {
        try std.testing.expectEqual(Outcome.word, write(&t, card.line(), 4, 0x1122_3344));
    }
    try std.testing.expectEqual(Outcome.lost, write(&t, card.line(), 4, 0));
    try std.testing.expectEqual(xfer.Phase.none, t.phase);

    // Single-block write at LBA 0 ends cleanly.
    t.arm(.write, 0, 1);
    for (0..xfer.words_per_block - 1) |_| {
        try std.testing.expectEqual(Outcome.word, write(&t, card.line(), 4, 0xCAFE_BABE));
    }
    try std.testing.expectEqual(Outcome.ended, write(&t, card.line(), 4, 0));
    try std.testing.expectEqual(@as(u32, 2), card.writes);
}
