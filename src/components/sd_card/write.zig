//! The data phase of an SD block write in SPI mode: the token the host sends
//! ahead of a block, the 512 payload bytes, and the two CRC bytes behind them.
//!
//! Split out of sd_card.zig the way sdhi/xfer.zig is split out of sdhi.zig.
//! The card owns commands and responses; this owns the bytes in between, and
//! it decides nothing about the image: a finished block is handed back as an
//! outcome and the card commits it, so the store and the protocol stay apart.
const std = @import("std");

const image = @import("image.zig");
const sd_crc = @import("crc.zig");

/// Where a write is between the command and the card's data response.
pub const Phase = enum {
    /// Not in a write at all.
    idle,
    /// Waiting for the data-start token, or the stop-tran that ends a
    /// multi-block write.
    token,
    /// Taking the 512 payload bytes.
    data,
    /// Taking the two CRC bytes behind them.
    crc,
};

/// The tokens the host sends on this path (SD physical layer, SPI mode).
pub const host_token = struct {
    /// Data-start for a single block, and for a read the card stages.
    pub const data: u8 = 0xFE;
    /// Data-start for one block of a multi-block write.
    pub const multi: u8 = 0xFC;
    /// Stop-tran: the multi-block write ends here.
    pub const stop: u8 = 0xFD;
};

/// A block the host has finished sending, with the verdict on its checksum.
pub const Commit = struct {
    block: u32,
    crc_ok: bool,
};

/// What feeding one byte did.
pub const Outcome = union(enum) {
    /// Still collecting.
    none,
    /// A whole block arrived; `buf` holds it.
    commit: Commit,
    /// A stop-tran ended a multi-block write.
    stopped,
};

pub const Write = struct {
    phase: Phase = .idle,
    multi: bool = false,
    overflowed: bool = false,
    /// The block this payload is for.
    block: u32 = 0,
    /// Payload bytes taken, then CRC bytes taken.
    count: usize = 0,
    /// The checksum the host sent, assembled big-endian.
    sent: u16 = 0,
    buf: image.Block = @splat(0),

    pub fn active(self: *const Write) bool {
        return self.phase != .idle;
    }

    /// A command accepted: from here the bytes on the line are the payload,
    /// not commands.
    pub fn begin(self: *Write, block: u32, multi: bool) void {
        self.phase = .token;
        self.multi = multi;
        self.overflowed = false;
        self.block = block;
        self.count = 0;
        self.sent = 0;
    }

    pub fn feed(self: *Write, tx: u8) Outcome {
        return switch (self.phase) {
            .token => self.takeToken(tx),
            .data => self.takeData(tx),
            .crc => self.takeCrc(tx),
            .idle => .none,
        };
    }

    /// A card waiting for a token ignores anything that is not one, which is
    /// how the host's idle clocking between command and payload passes.
    fn takeToken(self: *Write, tx: u8) Outcome {
        const expected = if (self.multi) host_token.multi else host_token.data;
        if (!self.overflowed and tx == expected) {
            self.phase = .data;
            self.count = 0;
            return .none;
        }
        if (self.multi and tx == host_token.stop) {
            self.phase = .idle;
            self.multi = false;
            self.overflowed = false;
            return .stopped;
        }
        return .none;
    }

    fn takeData(self: *Write, tx: u8) Outcome {
        self.buf[self.count] = tx;
        self.count += 1;
        if (self.count >= image.geometry.block_bytes) {
            self.phase = .crc;
            self.count = 0;
            self.sent = 0;
        }
        return .none;
    }

    fn takeCrc(self: *Write, tx: u8) Outcome {
        self.sent = (self.sent << 8) | tx;
        self.count += 1;
        if (self.count < 2) return .none;
        const done = Commit{ .block = self.block, .crc_ok = self.sent == sd_crc.crc16(&self.buf) };
        self.count = 0;
        if (self.multi) {
            if (std.math.add(u32, self.block, 1)) |next| {
                self.block = next;
            } else |_| {
                self.overflowed = true;
            }
            self.phase = .token;
        } else {
            self.phase = .idle;
        }
        return .{ .commit = done };
    }
};

const block_bytes = image.geometry.block_bytes;

/// Send a whole payload and its checksum, and hand back what the last byte
/// did, which is the only byte that finishes a block.
fn sendBlock(unit: *Write, fill: u8, crc: u16) Outcome {
    var index: usize = 0;
    while (index < block_bytes) : (index += 1) {
        _ = unit.feed(fill);
    }
    _ = unit.feed(@intCast(crc >> 8));
    return unit.feed(@intCast(crc & 0xFF));
}

test "a fresh write is not in a data phase at all" {
    var unit = Write{};
    try std.testing.expect(!unit.active());
    try std.testing.expectEqual(Outcome.none, unit.feed(0xFE));
}

test "the payload starts at the data token and not before it" {
    var unit = Write{};
    unit.begin(4, false);
    try std.testing.expect(unit.active());
    _ = unit.feed(0xFF);
    try std.testing.expectEqual(Phase.token, unit.phase);
    _ = unit.feed(host_token.data);
    try std.testing.expectEqual(Phase.data, unit.phase);
}

test "a whole block with a matching checksum commits" {
    var unit = Write{};
    unit.begin(4, false);
    _ = unit.feed(host_token.data);
    const payload: [block_bytes]u8 = @splat(0x5A);
    const done = sendBlock(&unit, 0x5A, sd_crc.crc16(&payload));
    try std.testing.expect(done.commit.crc_ok);
    try std.testing.expectEqual(@as(u32, 4), done.commit.block);
    try std.testing.expectEqualSlices(u8, &payload, &unit.buf);
    try std.testing.expect(!unit.active());
}

test "a checksum that does not match is reported, not hidden" {
    var unit = Write{};
    unit.begin(0, false);
    _ = unit.feed(host_token.data);
    const done = sendBlock(&unit, 0x11, 0x0000);
    try std.testing.expect(!done.commit.crc_ok);
}

test "a multi-block write re-arms on the next block" {
    var unit = Write{};
    unit.begin(8, true);
    _ = unit.feed(host_token.multi);
    const payload: [block_bytes]u8 = @splat(0);
    const first = sendBlock(&unit, 0, sd_crc.crc16(&payload));
    try std.testing.expectEqual(@as(u32, 8), first.commit.block);
    try std.testing.expectEqual(Phase.token, unit.phase);
    _ = unit.feed(host_token.multi);
    const second = sendBlock(&unit, 0, sd_crc.crc16(&payload));
    try std.testing.expectEqual(@as(u32, 9), second.commit.block);
}

test "stop-tran ends a multi-block write" {
    var unit = Write{};
    unit.begin(2, true);
    try std.testing.expectEqual(Outcome.stopped, unit.feed(host_token.stop));
    try std.testing.expect(!unit.active());
}

test "stop-tran is not a token a single-block write acts on" {
    var unit = Write{};
    unit.begin(2, false);
    try std.testing.expectEqual(Outcome.none, unit.feed(host_token.stop));
    try std.testing.expect(unit.active());
}

test "idle clocking between the command and the payload is ignored" {
    var unit = Write{};
    unit.begin(1, false);
    var index: usize = 0;
    while (index < 16) : (index += 1) {
        try std.testing.expectEqual(Outcome.none, unit.feed(0xFF));
    }
    try std.testing.expectEqual(Phase.token, unit.phase);
}

test "single-block write ignores multi token and multi-block write ignores single token" {
    var single = Write{};
    single.begin(1, false);
    try std.testing.expectEqual(Outcome.none, single.feed(host_token.multi));
    try std.testing.expectEqual(Phase.token, single.phase);

    var multi = Write{};
    multi.begin(1, true);
    try std.testing.expectEqual(Outcome.none, multi.feed(host_token.data));
    try std.testing.expectEqual(Phase.token, multi.phase);
}

test "multi-block write at u32 max never wraps around to block zero" {
    var unit = Write{};
    unit.begin(std.math.maxInt(u32), true);
    _ = unit.feed(host_token.multi);
    const payload: [block_bytes]u8 = @splat(0x22);
    const first = sendBlock(&unit, 0x22, sd_crc.crc16(&payload));
    try std.testing.expectEqual(std.math.maxInt(u32), first.commit.block);
    try std.testing.expect(unit.overflowed);
    try std.testing.expectEqual(Outcome.none, unit.feed(host_token.multi));
    try std.testing.expectEqual(Phase.token, unit.phase);
    try std.testing.expectEqual(Outcome.stopped, unit.feed(host_token.stop));
    try std.testing.expect(!unit.active());
}
