//! AIRCR: the software reset a firmware asks for, and the key that gates it.
//!
//! `ra8_reset_software_reset` (and CMSIS `NVIC_SystemReset` under it) ends the
//! same way every time: store `0x05FA` in the top half of AIRCR together with
//! SYSRESETREQ, then spin in a `for (;;)` waiting for the part to go away. The
//! PPB is plain RAM here, so that store landed in a word nothing read and the
//! firmware span out the rest of its budget in the wait loop.
//!
//! This block watches AIRCR at the same PPB seam used by the clocks and
//! interrupt controller: they
//! already read and write SCB words at the chunk boundary, so AIRCR is polled
//! there too rather than hooked per access. The cost is that a write is noticed
//! at the end of the chunk it happened in, and two writes inside one chunk are
//! seen as one. The reset request is the only thing here that has to be prompt,
//! and a chunk early or late makes no difference to it.
//!
//!   AIRCR 0xE000_ED0C (DDI0553 D1.2.6)
//!     VECTKEY     [31:16] write:  must be 0x05FA or the whole write is dropped
//!     VECTKEYSTAT [31:16] read:   always 0xFA05, never what was written
//!     PRIGROUP    [10:8]  retained, read/write
//!     SYSRESETREQ [2]     write-only, asks the system for a reset
//!     VECTCLRACTIVE [1]   write-only, and not modelled beyond being dropped
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const bank = @import("bank.zig");
const memmap = @import("../../core/memmap.zig");

/// The two halves of the key: what a write must carry, and what a read gives
/// back. They are byte-swapped versions of each other on purpose, so a driver
/// that feeds a read-back value straight into a write never unlocks anything.
pub const key = struct {
    pub const shift: u5 = 16;
    pub const write: u32 = 0x05FA;
    pub const read: u32 = 0xFA05;
    pub const mask: u32 = 0xFFFF_0000;

    /// What the register reads as with no group programmed: the key status
    /// half and nothing else. This is AIRCR's reset value on a little-endian
    /// part (ENDIANNESS reads zero).
    pub const status: u32 = read << shift;
};

pub const field = struct {
    /// VECTCLRACTIVE[1]: write-only, and only meaningful in debug halt.
    const vectclractive: u32 = 1 << 1;
    /// SYSRESETREQ[2]: ask the system for a reset.
    pub const sysresetreq: u32 = 1 << 2;
    /// SYSRESETREQS[3]: whether a Non-secure reset request is honoured.
    pub const sysresetreqs: u32 = 1 << 3;
    /// PRIGROUP[10:8]: the split between group and sub-priority.
    pub const prigroup: u32 = 0x0000_0700;
    /// BFHFNMINS[13] and PRIS[14]: the Secure-side configuration bits.
    pub const bfhfnmins: u32 = 1 << 13;
    pub const pris: u32 = 1 << 14;
    /// Secure-only configuration bits (RAZ/WI from Non-secure state).
    pub const secure_only: u32 = sysresetreqs | bfhfnmins | pris;
    /// Everything the register actually holds between writes. The reset
    /// request and VECTCLRACTIVE are write-only: they take effect and are
    /// gone, so neither survives into the next read.
    pub const retained: u32 = prigroup | sysresetreqs | bfhfnmins | pris;
};

/// The AIRCR model: what the register reads as, and what the firmware has
/// been asking it for.
///
/// `held` is the architectural read-back, which is also how a write is
/// detected: the poll compares the PPB word against it, and anything else is
/// something the firmware stored since the last boundary.
pub const Scb = struct {
    held: u32 = key.status,
    /// Writes the firmware made that this model had to decide about.
    writes: u32 = 0,
    /// Writes dropped for a missing or wrong VECTKEY.
    rejected: u32 = 0,
    /// Honoured SYSRESETREQ requests.
    requests: u32 = 0,

    pub fn init() Scb {
        return .{};
    }

    /// A run whose firmware never wrote AIRCR stays out of the report.
    pub fn quiet(self: *const Scb) bool {
        return self.writes == 0;
    }

    /// Put the reset value in the PPB word, so the first read is the key
    /// status rather than the zero the mapping starts at.
    pub fn prime(self: *Scb, core: anytype) !void {
        try core.writeWord(memmap.scb.aircr, self.held);
    }

    /// Look at AIRCR, decide what the write meant, and leave the register
    /// reading the way silicon would leave it. Returns whether the firmware
    /// asked for a reset.
    pub fn poll(self: *Scb, core: anytype) !bool {
        return self.pollIn(core, true);
    }

    /// Poll AIRCR from a specific Security state. When `secure` is false,
    /// Secure-only bits (`SYSRESETREQS`, `BFHFNMINS`, `PRIS`) are preserved
    /// and `SYSRESETREQ` is blocked whenever `SYSRESETREQS == 1` (DDI0553).
    pub fn pollIn(self: *Scb, core: anytype, secure: bool) !bool {
        const word = try core.readWord(memmap.scb.aircr);
        if (word == self.held) return false;
        self.writes +%= 1;
        if (word & key.mask != key.write << key.shift) {
            // No key, wrong key, or a key read back out of the register and
            // written straight in again: silicon discards the whole word.
            self.rejected +%= 1;
            try core.writeWord(memmap.scb.aircr, self.held);
            return false;
        }
        const locked = self.held & field.sysresetreqs != 0;
        const kept = if (secure)
            word & field.retained
        else
            (self.held & field.secure_only) | (word & (field.retained & ~field.secure_only));
        self.held = key.status | kept;
        try core.writeWord(memmap.scb.aircr, self.held);
        if (word & field.sysresetreq == 0 or (!secure and locked)) return false;
        self.requests +%= 1;
        return true;
    }

    /// The priority split the firmware programmed, as the field value.
    pub fn priorityGroup(self: *const Scb) u3 {
        return @intCast((self.held & field.prigroup) >> 8);
    }
};

const test_memmap = chip_root.core.memmap;

const test_scb = @This();

/// One PPB word, which is all AIRCR needs. The real engine is a heavier
/// fixture than this test wants and the model only ever touches one address.
const Ppb = struct {
    word: u32 = 0,

    pub fn readWord(self: *Ppb, address: u32) !u32 {
        try std.testing.expectEqual(test_memmap.scb.aircr, address);
        return self.word;
    }

    pub fn writeWord(self: *Ppb, address: u32, value: u32) !void {
        try std.testing.expectEqual(test_memmap.scb.aircr, address);
        self.word = value;
    }
};

/// A keyed write the firmware would make, as one word.
fn keyed(bits: u32) u32 {
    return (test_scb.key.write << test_scb.key.shift) | bits;
}

test "a fresh model is quiet" {
    const unit = test_scb.Scb.init();
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.requests);
}

test "priming puts the key status in the register" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    try std.testing.expectEqual(test_scb.key.status, ppb.word);
}

test "a boundary with no write decides nothing" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    try std.testing.expect(!try unit.poll(&ppb));
    try std.testing.expect(unit.quiet());
}

test "a keyed reset request is honoured" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(test_scb.field.sysresetreq);
    try std.testing.expect(try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u32, 1), unit.requests);
    try std.testing.expectEqual(@as(u32, 0), unit.rejected);
}

test "a reset request without the key resets nothing" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = test_scb.field.sysresetreq;
    try std.testing.expect(!try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u32, 0), unit.requests);
    try std.testing.expectEqual(@as(u32, 1), unit.rejected);
}

test "a discarded write leaves the register as it was" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = test_scb.field.sysresetreq;
    _ = try unit.poll(&ppb);
    try std.testing.expectEqual(test_scb.key.status, ppb.word);
}

test "a wrong key is as good as none" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = (0x05FB << test_scb.key.shift) | test_scb.field.sysresetreq;
    try std.testing.expect(!try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u32, 1), unit.rejected);
}

test "the read-back key is the status half, not the written one" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(test_scb.field.sysresetreq);
    _ = try unit.poll(&ppb);
    try std.testing.expectEqual(test_scb.key.read, ppb.word >> test_scb.key.shift);
}

test "the reset request does not read back set" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(test_scb.field.sysresetreq);
    _ = try unit.poll(&ppb);
    try std.testing.expectEqual(@as(u32, 0), ppb.word & test_scb.field.sysresetreq);
}

test "VECTCLRACTIVE is write-only too" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(test_scb.field.vectclractive);
    try std.testing.expect(!try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u32, 0), ppb.word & test_scb.field.vectclractive);
}

test "the priority group is retained" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(0x0000_0500);
    try std.testing.expect(!try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u3, 5), unit.priorityGroup());
    try std.testing.expectEqual(test_scb.key.status | 0x0000_0500, ppb.word);
}

test "a group write is a write, not a request" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(0x0000_0300);
    _ = try unit.poll(&ppb);
    try std.testing.expect(!unit.quiet());
    try std.testing.expectEqual(@as(u32, 1), unit.writes);
    try std.testing.expectEqual(@as(u32, 0), unit.requests);
}

test "a request keeps the group the previous write programmed" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(0x0000_0400);
    _ = try unit.poll(&ppb);
    ppb.word = keyed(0x0000_0400 | test_scb.field.sysresetreq);
    try std.testing.expect(try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u3, 4), unit.priorityGroup());
}

test "writing the read-back value straight back unlocks nothing" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    // A driver that reads AIRCR and ORs its request in without replacing the
    // key half writes 0xFA05....: the status half is not the write key.
    ppb.word = test_scb.key.status | test_scb.field.sysresetreq;
    try std.testing.expect(!try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u32, 1), unit.rejected);
}

test "two keyed requests count twice" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    ppb.word = keyed(test_scb.field.sysresetreq);
    try std.testing.expect(try unit.poll(&ppb));
    ppb.word = keyed(test_scb.field.sysresetreq);
    try std.testing.expect(try unit.poll(&ppb));
    try std.testing.expectEqual(@as(u32, 2), unit.requests);
    try std.testing.expectEqual(@as(u32, 2), unit.writes);
}

test {
    _ = bank;
}

test "SYSRESETREQS blocks Non-secure SYSRESETREQ and preserves Secure-only AIRCR bits" {
    var ppb = Ppb{};
    var unit = test_scb.Scb.init();
    try unit.prime(&ppb);
    const sec_bits = test_scb.field.sysresetreqs | test_scb.field.bfhfnmins | test_scb.field.pris;
    ppb.word = keyed(sec_bits | 0x0000_0500);
    try std.testing.expect(!try unit.pollIn(&ppb, true));

    // Non-secure write cannot clear Secure-only bits or trigger SYSRESETREQ while SYSRESETREQS == 1.
    ppb.word = keyed(test_scb.field.sysresetreq | 0x0000_0200);
    try std.testing.expect(!try unit.pollIn(&ppb, false));
    try std.testing.expectEqual(@as(u32, 0), unit.requests);
    try std.testing.expectEqual(sec_bits, ppb.word & sec_bits);

    // Secure SYSRESETREQ still succeeds while SYSRESETREQS == 1.
    ppb.word = keyed(sec_bits | test_scb.field.sysresetreq);
    try std.testing.expect(try unit.pollIn(&ppb, true));
    try std.testing.expectEqual(@as(u32, 1), unit.requests);

    // Once Secure clears SYSRESETREQS, Non-secure SYSRESETREQ is honoured.
    ppb.word = keyed(0);
    try std.testing.expect(!try unit.pollIn(&ppb, true));
    ppb.word = keyed(test_scb.field.sysresetreq);
    try std.testing.expect(try unit.pollIn(&ppb, false));
    try std.testing.expectEqual(@as(u32, 2), unit.requests);
}
