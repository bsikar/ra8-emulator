//! R_PSCU: the peripheral security attribution words, and the mask they hold
//! over the module-stop register beside them.
//!
//! (R_PSCU at 0x4020_4000, HUM Ch 51.8.1..51.8.4 "PSARB..PSARE" p 3284.) The
//! block opens with a reserved word and then carries one attribution register
//! per module-stop register: PSARB at +4 for MSTPCRB, PSARC at +8, PSARD at
//! +0xC, PSARE at +0x10. MSTPCRA has no PSAR at all, so its whole width stays
//! Secure-owned.
//!
//! PSAR bit N mirrors MSTPCRx bit N one for one, and a set bit means the
//! Secure side has delegated that peripheral to the Non-secure world. A
//! Secure write to a delegated module-stop bit is MASKED: the bit does not
//! change. So the PSAR value is directly the mask of bits a Secure write
//! cannot move, which is why mstp.zig consults this block on every store.
//!
//! WHY THIS IS NOT COSMETIC. ra8_hal/mstp.zig reads all four words at init
//! (priv_ra8_mstp_ns_mask_internal) and uses them as the DON'T-CARE mask of
//! its mandated read-back: `care = ~ns_mask`, then the settle poll checks
//! only the bits it owns. Its own comment says "on a non-TrustZone system the
//! mask is all-ones, so the check stays fully strict". While these four words
//! were unmodelled the bus answered out of an unmodelled cell, which
//! alternates 0 and 0xFFFF_FFFF per read, so the mask the driver got was a
//! function of how often the address had been touched rather than of the
//! attribution. Two consecutive reads of PSARB really do give 0 and then
//! 0xFFFF_FFFF. A read landing on the second phase makes `care` zero, and
//! the whole init read-back then passes without comparing anything: a
//! genuinely stuck MSTPCR register boots clean. Answering the attribution
//! is what makes it strict, and strict every time.
//!
//! No image here provisions TrustZone, so every PSAR reads its reset value of
//! 0 and the mask stays empty. The window is still modelled rather than
//! stubbed at zero, because a store has to be able to move it: an image that
//! delegates a peripheral must see the delegation take effect next door.

const std = @import("std");

const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

/// CMSAMON/SFSAMON, the memory split monitors in this block (RA8EMU-420).
pub const samon = @import("samon.zig");

/// R_PSCU geometry. The Non-secure alias is folded onto this base by the bus
/// before it ever gets here, the same way the MSTP window is.
pub const win_base: u32 = 0x4020_4000;
pub const win_span: u32 = 0x14;

/// One word per MSTPCR register, indexed the way mstp.zig indexes its own
/// shadow: 0 is MSTPCRA's slot, which is the reserved word and owns nothing.
pub const word_count: usize = 5;

/// Reset value (HUM Ch 51.8.1 p 3284): every peripheral Secure-owned.
pub const reset: u32 = 0;

/// The attribution words, and what the firmware did to them.
pub const Unit = struct {
    words: [word_count]u32 = @splat(reset),
    /// Stores that landed on a real attribution word.
    stores: u32 = 0,
    /// Stores that named the reserved word at +0, which is not a register.
    reserved_stores: u32 = 0,

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.reserved_stores == 0 and !self.anyDelegated();
    }

    /// True once any peripheral has been handed to the Non-secure world.
    pub fn anyDelegated(self: *const Unit) bool {
        for (self.words) |word| {
            if (word != 0) return true;
        }
        return false;
    }

    /// The mask of MSTPCRx bits a Secure write cannot move. MSTPCRA has no
    /// attribution register, so nothing in it is ever delegated.
    pub fn nonsecureMask(self: *const Unit, register: usize) u32 {
        if (register == 0 or register >= word_count) return 0;
        return self.words[register];
    }

    fn slotOf(address: u32) ?usize {
        const offset = address -% win_base;
        if (offset >= win_span) return null;
        return offset / 4;
    }

    pub fn read(self: *Unit, address: u32, width: u3) u32 {
        _ = width;
        const slot = slotOf(address) orelse return 0;
        if (slot == 0) return 0;
        return self.words[slot];
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        _ = width;
        const slot = slotOf(address) orelse return;
        if (slot == 0) {
            self.reserved_stores +%= 1;
            return;
        }
        self.words[slot] = value;
        self.stores +%= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "PSCU",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Unit = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const pscu = @This();

const mstp = chip_root.periph.mstp;

const psarb = pscu.win_base + 0x04;

const psare = pscu.win_base + 0x10;

test "every attribution word resets to Secure-owned" {
    var unit = pscu.Unit{};
    try std.testing.expectEqual(@as(u32, 0), unit.read(psarb, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(psare, 4));
    try std.testing.expect(!unit.anyDelegated());
    try std.testing.expect(unit.quiet());
}

test "the reserved word at the base is not a register" {
    var unit = pscu.Unit{};
    unit.write(pscu.win_base, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(pscu.win_base, 4));
    try std.testing.expectEqual(@as(u32, 1), unit.reserved_stores);
    try std.testing.expectEqual(@as(u32, 0), unit.stores);
    try std.testing.expect(!unit.anyDelegated());
}

test "MSTPCRA has no attribution register, so nothing in it is delegated" {
    var unit = pscu.Unit{};
    unit.write(psarb, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.nonsecureMask(0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), unit.nonsecureMask(1));
}

test "a store lands on the word it names and nowhere else" {
    var unit = pscu.Unit{};
    unit.write(psare, 4, 1 << 31);
    try std.testing.expectEqual(@as(u32, 1 << 31), unit.nonsecureMask(4));
    try std.testing.expectEqual(@as(u32, 0), unit.nonsecureMask(2));
    try std.testing.expectEqual(@as(u32, 1), unit.stores);
    try std.testing.expect(unit.anyDelegated());
    try std.testing.expect(!unit.quiet());
}

test "a Secure store cannot move a delegated module-stop bit" {
    var words = pscu.Unit{};
    words.write(psarb, 4, 1 << 11);
    var modules = mstp.Mstp{ .attribution = &words };
    const mstpcrb = mstp.win_base + 4;
    modules.applyWrite(mstpcrb, 4, 0);
    // Bit 11 was delegated, so it keeps the value the Secure write refused
    // to clear; every other bit in the register cleared.
    try std.testing.expectEqual(@as(u32, 1 << 11), modules.readReg(mstpcrb, 4));
    try std.testing.expect(modules.masked_writes != 0);
}

test "with nothing delegated a Secure store moves the whole register" {
    var words = pscu.Unit{};
    var modules = mstp.Mstp{ .attribution = &words };
    const mstpcrb = mstp.win_base + 4;
    modules.applyWrite(mstpcrb, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), modules.readReg(mstpcrb, 4));
    try std.testing.expectEqual(@as(u32, 0), modules.masked_writes);
}

test "a board with no attribution block delegates nothing" {
    var modules = mstp.Mstp{};
    const mstpcre = mstp.win_base + 0x10;
    modules.applyWrite(mstpcre, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), modules.readReg(mstpcre, 4));
    try std.testing.expectEqual(@as(u32, 0), modules.masked_writes);
}

const test_samon = pscu.samon;

test "an unprogrammed CMSAMON and SFSAMON read the blank part's area" {
    const unit = test_samon.Unit{};
    try std.testing.expectEqual(@as(u32, 0x1FF) << 15, unit.read(test_samon.cms_address, 4));
    try std.testing.expectEqual(@as(u32, 0x1FF) << 15, unit.read(test_samon.sfs_address, 4));
}

test "each monitor reads its own programmed area in bits 23:15" {
    const unit = test_samon.Unit{ .cms = 2, .sfs = 5 };
    try std.testing.expectEqual(@as(u32, 2) << 15, unit.read(test_samon.cms_address, 4));
    try std.testing.expectEqual(@as(u32, 5) << 15, unit.read(test_samon.sfs_address, 4));
}

test "the monitors drop stores and count them" {
    var unit = test_samon.Unit{ .cms = 2 };
    unit.write(test_samon.cms_address, 4, 0);
    unit.write(test_samon.sfs_address, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 2) << 15, unit.read(test_samon.cms_address, 4));
    try std.testing.expectEqual(@as(u32, 2), unit.ignored_stores);
}

test "the CMS area a monitor reads is the one the IDAU narrows code by" {
    const unit = test_samon.Unit{ .cms = 2 };
    const area: u9 = @intCast(unit.read(test_samon.cms_address, 4) >> test_samon.area_shift);
    const map = chip_root.periph.sau.idau.Map{ .code_secure = chip_root.periph.sau.idau.cmsBytes(area) };
    const State = chip_root.periph.sau.attribution.State;
    try std.testing.expectEqual(State.secure, map.answer(0x1200_FFFF).state);
    try std.testing.expectEqual(State.non_secure, map.answer(0x1201_0000).state);
}

test "the two monitor windows sit at PSCU +0x30 and +0x3C, four bytes each" {
    var unit = test_samon.Unit{};
    const windows = unit.blocks();
    try std.testing.expectEqual(@as(u32, 0x4020_4030), windows[0].base);
    try std.testing.expectEqual(@as(u32, 0x4020_403C), windows[1].base);
    try std.testing.expectEqual(@as(u32, 4), windows[0].size);
    try std.testing.expect(windows[0].base >= pscu.win_base + pscu.win_span);
}

test "DLMMON resets to OEM state at +0x38 and ignores software stores" {
    var unit = test_samon.Unit{};
    const dlm_win = unit.dlmBlock();
    try std.testing.expectEqual(@as(u32, 0x4020_4038), dlm_win.base);
    try std.testing.expectEqual(@as(u32, 4), dlm_win.size);
    try std.testing.expectEqual(@as(u32, 0x4), unit.read(test_samon.dlm_address, 4));
    unit.write(test_samon.dlm_address, 4, 0x0);
    try std.testing.expectEqual(@as(u32, 0x4), unit.read(test_samon.dlm_address, 4));
    try std.testing.expectEqual(@as(u32, 1), unit.ignored_stores);
    const rma_unit = test_samon.Unit{ .dlm = 0x8 };
    try std.testing.expectEqual(@as(u32, 0x8), rma_unit.read(test_samon.dlm_address, 4));
}

test {
    _ = test_samon;
}
