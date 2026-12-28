//! SRAMPRCR: the half-word key that decides whether a store to the SRAM
//! controller's configuration registers lands at all.
//!
//! The control window opens with two protection registers, SRAMPRCR_S at
//! +0x00 and SRAMPRCR_NS at +0x04, both 16 bits. The upper byte is the key
//! KW and has to read 0xA5 for the store to be looked at; the bottom bit PR
//! is the write enable. 0xA501 opens SRAMWTSC, SRAMCRn and SRAMECCRGNn to
//! writes and 0xA500 shuts them again, and a store carrying any other key is
//! not a lock change at all: the register keeps the state it had.
//!
//! Grounded on ra8-firmware's ra8_hal/regs/sram.zig on zig/dev, which carries the
//! window table (PRCR_S 0x00, PRCR_NS 0x04, WTSC 0x08, CRn 0x10..0x1C,
//! ECCRGNn 0x30..0x3C) and the key enumeration ra8_sram_prcr_unlock
//! 0xA501, ra8_sram_prcr_lock 0xA500, ra8_sram_prcr_kw 0xA500 and
//! ra8_sram_prcr_pr_msk 0x0001, citing HUM Ch 58.2.4 p 3530. Its driver
//! ra8_hal/sram.zig drives exactly that: internal_write_cr_locked,
//! internal_write_eccrgn_locked and internal_write_wtsc_locked each unlock,
//! write the one register, and re-lock.
//!
//! WHICH REGISTERS THE KEY GUARDS is the HUM's own list and no wider. The
//! error side of the block is outside it: SRAMESR is what the decoder found,
//! SRAMESCLR is how firmware clears it and SRAMEARnm is where the address is
//! parked, and none of the three is a configuration register the protection
//! register names. A locked controller still reports and still clears.
//!
//! NOT MODELLED, AND NOT GUESSED: what SRAMPRCR reads back. The header gives
//! the values to write and no read behaviour, and silicon commonly answers a
//! key field as zero. The store is interpreted for the lock decision here and
//! the shadow still answers the read, so a driver's read-modify-write of the
//! register survives unchanged; only the effect of the key is modelled, not a
//! readback nobody in either tree has written down. The secure and
//! non-secure copies are tracked separately and either one open is enough,
//! because TrustZone partitioning is not modelled here and the bare-metal
//! build drives the secure alias.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Where the two protection registers and the registers they guard sit
/// (ra8_hal/regs/sram.zig window table).
pub const off = struct {
    pub const prcr_s: u32 = 0x00;
    pub const prcr_ns: u32 = 0x04;
    pub const wtsc: u32 = 0x08;
    pub const cr0: u32 = 0x10;
    pub const eccrgn0: u32 = 0x30;
};

/// SRAMPRCR's two fields (ra8_sram_prcr_*).
pub const key = struct {
    /// KW[7:0] sits in the top half and has to carry this to be heard.
    pub const word: u16 = 0xA5;
    pub const shift: u4 = 8;
    /// PR, the write enable the key admits.
    pub const enable: u16 = 0x0001;
    pub const unlock: u16 = 0xA501;
    pub const lock: u16 = 0xA500;
};

/// The guarded registers, as counts of consecutive words from their first.
pub const guarded = struct {
    pub const banks: u32 = 4;
    pub const stride: u32 = 4;
};

/// Which protection register a store landed on.
pub const Half = enum { secure, non_secure };

/// A store's effect on the lock.
pub const Effect = enum {
    /// Not a protection register at all.
    elsewhere,
    /// The key was right and the lock moved.
    accepted,
    /// The key was wrong, so the lock kept the state it had.
    ignored,
};

/// Whether a store to a guarded register is allowed through.
pub const Verdict = enum { unguarded, allowed, blocked };

/// The protection state of one SRAM controller.
pub const Lock = struct {
    open_secure: bool = false,
    open_non_secure: bool = false,
    /// Key writes that moved the lock.
    accepted: u32 = 0,
    /// Key writes whose KW field was not 0xA5.
    ignored: u32 = 0,
    /// Guarded stores refused because both halves were locked.
    blocked: u32 = 0,
    /// Guarded stores that went through.
    allowed: u32 = 0,

    pub fn quiet(self: *const Lock) bool {
        return self.accepted == 0 and self.ignored == 0 and
            self.blocked == 0 and self.allowed == 0;
    }

    pub fn open(self: *const Lock) bool {
        return self.open_secure or self.open_non_secure;
    }

    /// A store to one of the two protection registers. A value whose key
    /// field is not 0xA5 leaves the lock exactly as it was.
    pub fn latch(self: *Lock, offset: u32, value: u32) Effect {
        const half = halfOf(offset) orelse return .elsewhere;
        const word: u16 = @truncate(value);
        if (word >> key.shift != key.word) {
            self.ignored +%= 1;
            return .ignored;
        }
        const opened = word & key.enable != 0;
        switch (half) {
            .secure => self.open_secure = opened,
            .non_secure => self.open_non_secure = opened,
        }
        self.accepted +%= 1;
        return .accepted;
    }

    /// A store anywhere else in the window. Only the registers SRAMPRCR
    /// names are held back.
    pub fn admit(self: *Lock, offset: u32) Verdict {
        if (!guards(offset)) return .unguarded;
        if (self.open()) {
            self.allowed +%= 1;
            return .allowed;
        }
        self.blocked +%= 1;
        return .blocked;
    }
};

/// Which protection register this offset is, if it is one.
fn halfOf(offset: u32) ?Half {
    return switch (offset) {
        off.prcr_s => .secure,
        off.prcr_ns => .non_secure,
        else => null,
    };
}

/// SRAMWTSC, the four SRAMCRn and the four SRAMECCRGNn, and nothing else.
fn guards(offset: u32) bool {
    if (offset >= off.wtsc and offset < off.wtsc + guarded.stride) return true;
    return inArray(offset, off.cr0) or inArray(offset, off.eccrgn0);
}

fn inArray(offset: u32, first: u32) bool {
    if (offset < first) return false;
    const span = guarded.stride * guarded.banks;
    return offset - first < span;
}

const testing = std.testing;

const test_lock = chip_root.periph.sram.lock;

test "a fresh controller is locked" {
    const guard = test_lock.Lock{};
    try testing.expect(!guard.open());
    try testing.expect(guard.quiet());
}

test "the unlock value opens the secure half" {
    var guard = test_lock.Lock{};
    try testing.expectEqual(test_lock.Effect.accepted, guard.latch(test_lock.off.prcr_s, test_lock.key.unlock));
    try testing.expect(guard.open_secure);
    try testing.expect(guard.open());
    try testing.expectEqual(@as(u32, 1), guard.accepted);
}

test "the lock value shuts it again" {
    var guard = test_lock.Lock{};
    _ = guard.latch(test_lock.off.prcr_s, test_lock.key.unlock);
    try testing.expectEqual(test_lock.Effect.accepted, guard.latch(test_lock.off.prcr_s, test_lock.key.lock));
    try testing.expect(!guard.open());
    try testing.expectEqual(@as(u32, 2), guard.accepted);
}

test "a wrong key leaves the lock exactly as it was" {
    var guard = test_lock.Lock{};
    _ = guard.latch(test_lock.off.prcr_s, test_lock.key.unlock);
    try testing.expectEqual(test_lock.Effect.ignored, guard.latch(test_lock.off.prcr_s, 0x0000));
    try testing.expect(guard.open_secure);
    try testing.expectEqual(@as(u32, 1), guard.ignored);
}

test "a wrong key cannot open a locked controller either" {
    var guard = test_lock.Lock{};
    try testing.expectEqual(test_lock.Effect.ignored, guard.latch(test_lock.off.prcr_s, 0x5A01));
    try testing.expect(!guard.open());
}

test "the non-secure copy is its own lock" {
    var guard = test_lock.Lock{};
    _ = guard.latch(test_lock.off.prcr_ns, test_lock.key.unlock);
    try testing.expect(!guard.open_secure);
    try testing.expect(guard.open_non_secure);
    try testing.expect(guard.open());
}

test "either half open is enough" {
    var guard = test_lock.Lock{};
    _ = guard.latch(test_lock.off.prcr_s, test_lock.key.unlock);
    _ = guard.latch(test_lock.off.prcr_ns, test_lock.key.unlock);
    _ = guard.latch(test_lock.off.prcr_s, test_lock.key.lock);
    try testing.expect(guard.open());
}

test "an offset that is not a protection register latches nothing" {
    var guard = test_lock.Lock{};
    try testing.expectEqual(test_lock.Effect.elsewhere, guard.latch(test_lock.off.wtsc, test_lock.key.unlock));
    try testing.expect(!guard.open());
    try testing.expect(guard.quiet());
}

test "the key is read from the low half-word" {
    var guard = test_lock.Lock{};
    _ = guard.latch(test_lock.off.prcr_s, 0xDEAD_A501);
    try testing.expect(guard.open_secure);
}

test "the guarded list is the wait-state register, the four CRn and the four ECCRGNn" {
    try testing.expect(test_lock.guards(test_lock.off.wtsc));
    for (0..test_lock.guarded.banks) |bank| {
        const step: u32 = @intCast(bank * test_lock.guarded.stride);
        try testing.expect(test_lock.guards(test_lock.off.cr0 + step));
        try testing.expect(test_lock.guards(test_lock.off.eccrgn0 + step));
    }
}

test "the error side of the block is not guarded" {
    try testing.expect(!test_lock.guards(test_lock.off.prcr_s));
    try testing.expect(!test_lock.guards(test_lock.off.prcr_ns));
    try testing.expect(!test_lock.guards(0x40));
    try testing.expect(!test_lock.guards(0x48));
    try testing.expect(!test_lock.guards(0x50));
}

test "one past each guarded array is outside it" {
    const span = test_lock.guarded.stride * test_lock.guarded.banks;
    try testing.expect(!test_lock.guards(test_lock.off.cr0 + span));
    try testing.expect(!test_lock.guards(test_lock.off.eccrgn0 + span));
    try testing.expect(!test_lock.guards(test_lock.off.cr0 - 4));
}

test "a guarded store is blocked while locked" {
    var guard = test_lock.Lock{};
    try testing.expectEqual(test_lock.Verdict.blocked, guard.admit(test_lock.off.cr0));
    try testing.expectEqual(@as(u32, 1), guard.blocked);
    try testing.expectEqual(@as(u32, 0), guard.allowed);
}

test "a guarded store goes through once the key is in" {
    var guard = test_lock.Lock{};
    _ = guard.latch(test_lock.off.prcr_s, test_lock.key.unlock);
    try testing.expectEqual(test_lock.Verdict.allowed, guard.admit(test_lock.off.cr0));
    try testing.expectEqual(@as(u32, 1), guard.allowed);
}

test "an unguarded store is neither allowed nor blocked" {
    var guard = test_lock.Lock{};
    try testing.expectEqual(test_lock.Verdict.unguarded, guard.admit(0x40));
    try testing.expect(guard.quiet());
}

test "the driver's unlock, write, re-lock leaves the controller shut" {
    var guard = test_lock.Lock{};
    _ = guard.latch(test_lock.off.prcr_s, test_lock.key.unlock);
    try testing.expectEqual(test_lock.Verdict.allowed, guard.admit(test_lock.off.eccrgn0));
    _ = guard.latch(test_lock.off.prcr_s, test_lock.key.lock);
    try testing.expectEqual(test_lock.Verdict.blocked, guard.admit(test_lock.off.eccrgn0));
}

test "halfOf names the two protection registers and nothing else" {
    try testing.expectEqual(test_lock.Half.secure, test_lock.halfOf(test_lock.off.prcr_s).?);
    try testing.expectEqual(test_lock.Half.non_secure, test_lock.halfOf(test_lock.off.prcr_ns).?);
    try testing.expect(test_lock.halfOf(test_lock.off.wtsc) == null);
}

test "sub-word byte offsets inside SRAMWTSC stay guarded while locked" {
    var guard = test_lock.Lock{};
    for (1..test_lock.guarded.stride) |lane| {
        const at = test_lock.off.wtsc + @as(u32, @intCast(lane));
        try testing.expect(test_lock.guards(at));
        try testing.expectEqual(test_lock.Verdict.blocked, guard.admit(at));
    }
    try testing.expect(!test_lock.guards(test_lock.off.wtsc + test_lock.guarded.stride));
}
