//! Write-one-to-clear on CFSR, HFSR, SFSR and AFSR.
//!
//! Every bit in CFSR (0xE000_ED28), HFSR (0xE000_ED2C) and SFSR
//! (0xE000_EDE4) is cleared by writing a one to it, and a zero leaves it
//! alone (DDI0553 D1.2.11, D1.2.12, and SFSR in the Security Extension). A fault handler acknowledges a fault with
//! `CFSR = CFSR`: it
//! writes back exactly the bits it read, and they go down. The PPB here is
//! plain RAM, so that store leaves the word exactly as it was, and the
//! handler that checks the status went down reads the same fault forever.
//!
//! The write hook sees each store before it lands, so it cannot rewrite the
//! word itself: the store would overwrite whatever it put there. It latches
//! the store here instead, and the latch is applied at the next chunk
//! boundary, where the PPB is polled anyway. Until then a read of the word
//! returns what the firmware wrote. That window is at most one stretch.
//!
//! A stretch can hold several stores, and nothing on this board sets a
//! fault bit inside one: the MPU's synthesised faults are latched at the
//! boundary. So the word owed is the one from before the first store, less
//! every bit any of the stores wrote. A bit that came up after the last
//! store (one the boundary set before this latch was applied) is kept.
//!
//! Byte and halfword stores are honoured lane by lane, because CMSIS
//! reaches MMFSR, BFSR and UFSR as byte, byte and halfword registers.

const std = @import("std");

const memmap = @import("../../core/memmap.zig");

const chip_root = @import("../../root.zig");

/// The Secure Fault Status Register. src/chip/periph/secure_fault.zig raises
/// into it; it lives here so the store hook can watch it without pulling
/// the fault routing into the core.
pub const sfsr: u32 = 0xE000_EDE4;

/// One status word's owed clear.
pub const Pending = struct {
    /// The word as it stood before the first store this stretch.
    before: u32 = 0,
    /// Every bit any store wrote a one to.
    clear: u32 = 0,
    /// The word as the last store left it in RAM.
    stored: u32 = 0,
    dirty: bool = false,
};

pub const Clears = struct {
    cfsr: Pending = .{},
    hfsr: Pending = .{},
    sfsr: Pending = .{},
    afsr: Pending = .{},
    /// How many stores were latched, for a report or a test to read.
    stores: u32 = 0,

    pub fn init() Clears {
        return .{};
    }

    /// The pending clear a store at `address` belongs to, or null when the
    /// address is not one of the status words.
    pub fn slot(self: *Clears, address: u32) ?*Pending {
        return switch (address & ~@as(u32, 3)) {
            memmap.scb.cfsr => &self.cfsr,
            memmap.scb.hfsr => &self.hfsr,
            sfsr => &self.sfsr,
            memmap.scb.afsr => &self.afsr,
            else => null,
        };
    }

    /// Latch one store of `size` bytes at `address`, with `standing` the
    /// whole word as it reads before the store lands.
    pub fn record(self: *Clears, address: u32, size: u32, value: u32, standing: u32) void {
        if (size == 0) return;
        const pending = self.slot(address) orelse return;
        const shift: u5 = @intCast((address & 3) * 8);
        const lanes = laneMask(size) << shift;
        const written = (value << shift) & lanes;
        if (!pending.dirty) {
            pending.before = standing;
            pending.dirty = true;
        }
        pending.clear |= written;
        pending.stored = (standing & ~lanes) | written;
        self.stores +%= 1;
    }

    /// Write the owed words back and forget the latch.
    pub fn apply(self: *Clears, core: anytype) !void {
        try settle(&self.cfsr, core, memmap.scb.cfsr);
        try settle(&self.hfsr, core, memmap.scb.hfsr);
        try settle(&self.sfsr, core, sfsr);
        try settle(&self.afsr, core, memmap.scb.afsr);
    }
};

fn settle(pending: *Pending, core: anytype, address: u32) !void {
    if (!pending.dirty) return;
    const now = try core.readWord(address);
    const raised_since = now & ~pending.stored;
    try core.writeWord(address, (pending.before & ~pending.clear) | raised_since);
    pending.* = .{};
}

fn laneMask(size: u32) u32 {
    return switch (size) {
        0 => 0,
        1 => 0x0000_00FF,
        2 => 0x0000_FFFF,
        else => 0xFFFF_FFFF,
    };
}

const fault_clear = @This();

const test_memmap = chip_root.core.memmap;

/// The two status words as plain memory, standing in for a core's PPB.
const Words = struct {
    cfsr: u32 = 0,
    hfsr: u32 = 0,
    sfsr: u32 = 0,
    afsr: u32 = 0,

    fn at(self: *Words, address: u32) *u32 {
        if (address == fault_clear.sfsr) return &self.sfsr;
        if (address == test_memmap.scb.afsr) return &self.afsr;
        return if (address == test_memmap.scb.cfsr) &self.cfsr else &self.hfsr;
    }

    pub fn readWord(self: *Words, address: u32) !u32 {
        return self.at(address).*;
    }

    pub fn writeWord(self: *Words, address: u32, value: u32) !void {
        self.at(address).* = value;
    }

    /// What a store does to RAM, after the hook has latched it.
    fn store(self: *Words, clears: *fault_clear.Clears, address: u32, size: u32, value: u32) void {
        const word = self.at(address & ~@as(u32, 3));
        clears.record(address, size, value, word.*);
        const shift: u5 = @intCast((address & 3) * 8);
        const lanes: u32 = (if (size >= 4) 0xFFFF_FFFF else (@as(u32, 1) << @intCast(size * 8)) - 1) << shift;
        word.* = (word.* & ~lanes) | ((value << shift) & lanes);
    }
};

test "writing CFSR back to itself clears every bit it read" {
    var words = Words{ .cfsr = 0x0000_0082 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.cfsr, 4, words.cfsr);
    // Plain RAM: the store left the fault standing until the boundary.
    try std.testing.expectEqual(@as(u32, 0x82), words.cfsr);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0), words.cfsr);
}

test "a zero written to a bit leaves it standing" {
    var words = Words{ .cfsr = 0x0001_0082 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.cfsr, 4, 0x0000_0002);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x0001_0080), words.cfsr);
}

test "a byte store to BFSR clears BusFault bits only" {
    var words = Words{ .cfsr = 0x0001_8282 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.cfsr + 1, 1, 0x82);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x0001_0082), words.cfsr);
}

test "a halfword store to UFSR clears UsageFault bits only" {
    var words = Words{ .cfsr = 0x0201_0082 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.cfsr + 2, 2, 0x0200);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x0001_0082), words.cfsr);
}

test "several stores in one stretch clear the union of their ones" {
    var words = Words{ .cfsr = 0x0000_8283 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.cfsr, 4, 0x0000_0001);
    words.store(&clears, test_memmap.scb.cfsr, 4, 0x0000_8200);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x0000_0082), words.cfsr);
    try std.testing.expectEqual(@as(u32, 2), clears.stores);
}

test "a bit raised after the store survives the clear" {
    var words = Words{ .cfsr = 0x0000_0082 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.cfsr, 4, 0x0000_0082);
    // The boundary latches a new MemManage before the clear is applied.
    words.cfsr |= 0x0000_0001;
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x0000_0001), words.cfsr);
}

test "HFSR is cleared on its own, and CFSR is left alone" {
    var words = Words{ .cfsr = 0x0000_0082, .hfsr = 0x4000_0000 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.hfsr, 4, 0x4000_0000);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0), words.hfsr);
    try std.testing.expectEqual(@as(u32, 0x82), words.cfsr);
}

test "an apply with nothing latched writes nothing" {
    var words = Words{ .cfsr = 0x0000_0082 };
    var clears = fault_clear.Clears.init();
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x82), words.cfsr);
    try std.testing.expect(clears.slot(test_memmap.scb.cfsr + 0x10) == null);
}

test "writing SFSR back to itself clears it and leaves CFSR alone" {
    var words = Words{ .cfsr = 0x82, .sfsr = 0x48 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, fault_clear.sfsr, 4, words.sfsr);
    try std.testing.expectEqual(@as(u32, 0x48), words.sfsr);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0), words.sfsr);
    try std.testing.expectEqual(@as(u32, 0x82), words.cfsr);
}

test "a zero written to SFSR leaves every SecureFault bit standing" {
    var words = Words{ .sfsr = 0x10 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, fault_clear.sfsr, 4, 0);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x10), words.sfsr);
}

test "writing AFSR back to itself clears the bits it read" {
    var words = Words{ .afsr = 0x0008_0000 };
    var clears = fault_clear.Clears.init();
    words.store(&clears, test_memmap.scb.afsr, 4, words.afsr);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0), words.afsr);
}

test "zero-width store is ignored instead of clearing the whole status word" {
    var words = Words{ .cfsr = 0x0000_0082 };
    var clears = fault_clear.Clears.init();
    clears.record(test_memmap.scb.cfsr, 0, 0xFFFF_FFFF, words.cfsr);
    try std.testing.expectEqual(@as(u32, 0), clears.stores);
    try clears.apply(&words);
    try std.testing.expectEqual(@as(u32, 0x0000_0082), words.cfsr);
}
