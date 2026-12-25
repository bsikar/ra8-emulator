//! The extra-MRAM option-setting cells: what a Program command is allowed to
//! target, and what it is allowed to do to a cell that was already written.
//!
//! HUM Ch 5 Figure 5.2 p 237 labels this region "Extra MRAM
//! (option-setting memory)". It is not a data flash and the RA8D2 has no
//! user EEPROM: HUM Ch 59.7.4.5 Table 59.15 p 3592 enumerates every address
//! the Program command accepts and they all lie between 0x02E0_7600 and
//! 0x02E1_79F0, holding the FSBL setting, the measurement report and code
//! certificate addresses, general-purpose OTP, PBPS, POFSPS, REVOKE, the
//! HUK-zeroize enable and the anti-rollback counter.
//!
//! One-time programmable is the part dev leaves out. Its own header says
//! so: "a real OTP cell cannot be erased and re-programmed, so an emulator
//! pass for an erase/rewrite demo is optimistic". dev programs through to
//! guest RAM, so a rewrite demo passes there every time. Here a cell only
//! ever loses bits, the way the silicon does, and a command asking for a
//! bit back is refused rather than quietly doing less than it asked.
//!
//! The store is sparse: a run programs a word or two of option memory and
//! leaves the rest alone, so only what was written is held. A cell nobody
//! has programmed reads as erased.
const std = @import("std");

/// Program targets and cells named by HUM Ch 59.7.1 Table 59.10 and
/// Ch 59.7.4.5 Table 59.15.
pub const window = struct {
    pub const lo: u32 = 0x02E0_7600;
    /// Last Program start address, not the end of a contiguous data array.
    pub const hi: u32 = 0x02E1_79F0;
    pub const program_bytes: u32 = 16;
    /// What an unprogrammed cell holds.
    pub const erased: u8 = 0xFF;
    /// Non-Secure alias for PBPS (HUM Table 59.15 p 3592).
    pub const ns_pbps_lo: u32 = 0x12E1_7780;
    pub const ns_pbps_last: u32 = 0x12E1_77FF;
    pub const ns_pbps_size: u32 = ns_pbps_last - ns_pbps_lo + 1;
    pub const ns_offset: u32 = 0x1000_0000;

    /// Fold the Non-Secure PBPS alias onto its canonical Secure address.
    pub fn canonical(address: u32) u32 {
        if (inRange(address, ns_pbps_lo, ns_pbps_last)) return address - ns_offset;
        return address;
    }

    pub fn holds(address: u32, len: usize) bool {
        if (len == 0 or len > program_bytes) return false;
        const target = canonical(address);
        if (target % program_bytes != 0) return false;
        return isTarget(target);
    }

    /// Whether a single byte address falls inside any Table 59.15 OTP target unit.
    pub fn holdsByte(address: u32) bool {
        const target = canonical(address);
        return isTarget(target & ~(program_bytes - 1));
    }

    /// Whether `address` is already a canonical Secure byte address inside a
    /// Table 59.15 OTP unit (rejects uncanonicalized Non-Secure PBPS aliases).
    pub fn holdsCanonicalByte(address: u32) bool {
        return canonical(address) == address and holdsByte(address);
    }

    /// HUM Ch 59.7.1 Table 59.10 pp 3584-3585: OTP areas with ECC
    /// (FSBLCTRL0..2, SAMR/SACC, GPOTP) accept only one 16-byte program of
    /// distinct data because reprogramming different bytes requires ECC
    /// bits to flip 0 -> 1. OTP areas without ECC (PBPS_SEC, PBPS, POFSPS,
    /// REVOKE, ZHUK, ARCLS/ARCCS, Reserved) allow repeated bit-clearing
    /// programs as long as no bit transitions 0 -> 1.
    fn hasEcc(address: u32) bool {
        const target = canonical(address);
        return inRange(target, 0x02E0_7600, 0x02E0_76FF);
    }

    fn isTarget(address: u32) bool {
        return address == lo or
            inRange(address, 0x02E0_7610, 0x02E0_7690) or
            inRange(address, 0x02E0_76A0, 0x02E0_76F0) or
            inRange(address, 0x02E1_7700, 0x02E1_7770) or
            inRange(address, 0x02E1_7780, 0x02E1_77F0) or
            address == 0x02E1_7900 or
            address == 0x02E1_7910 or
            address == 0x02E1_7920 or
            address == 0x02E1_7930 or
            inRange(address, 0x02E1_7950, 0x02E1_79F0);
    }

    fn inRange(address: u32, first: u32, last: u32) bool {
        return address >= first and address <= last;
    }
};

/// The cells something has programmed, by address.
pub const Cells = struct {
    written: std.AutoHashMap(u32, u8),

    pub fn init(allocator: std.mem.Allocator) Cells {
        return .{ .written = std.AutoHashMap(u32, u8).init(allocator) };
    }

    pub fn deinit(self: *Cells) void {
        self.written.deinit();
    }

    /// Cells currently holding something other than the erased value.
    pub fn live(self: *const Cells) u32 {
        return self.written.count();
    }

    pub fn byte(self: *const Cells, address: u32) u8 {
        return self.written.get(window.canonical(address)) orelse window.erased;
    }

    /// Read a little-endian 16-bit option word directly from OTP cells.
    pub fn readHalfword(self: *const Cells, address: u32) u16 {
        const lo: u16 = self.byte(address);
        const hi: u16 = self.byte(address +% 1);
        return lo | (hi << 8);
    }

    /// Whether any byte in the 16-byte unit holding `address` was already programmed.
    fn unitProgrammed(self: *const Cells, address: u32) bool {
        const base = address & ~(window.program_bytes - 1);
        var offset: u32 = 0;
        while (offset < window.program_bytes) : (offset += 1) {
            if (self.byte(base + offset) != window.erased) return true;
        }
        return false;
    }

    fn differs(self: *const Cells, address: u32, payload: []const u8) bool {
        for (payload, 0..) |value, index| {
            const at = address +% @as(u32, @intCast(index));
            if (value != self.byte(at)) return true;
        }
        return false;
    }

    /// Whether this payload violates the OTP rules for `address`:
    /// - Any OTP cell refuses a 0 -> 1 bit transition.
    /// - An ECC-protected OTP unit (HUM Table 59.10) refuses reprogramming
    ///   different data once any byte in that 16-byte unit has been programmed.
    pub fn rewrites(self: *const Cells, address: u32, payload: []const u8) bool {
        const target = window.canonical(address);
        for (payload, 0..) |value, index| {
            const at = target +% @as(u32, @intCast(index));
            const current = self.byte(at);
            if (value & current != value) return true;
        }
        if (window.hasEcc(target) and self.unitProgrammed(target)) {
            return self.differs(target, payload);
        }
        return false;
    }

    /// Program the payload. Bits only clear, so what lands is the cell and
    /// the byte ANDed together.
    pub fn program(self: *Cells, address: u32, payload: []const u8) !void {
        const target = window.canonical(address);
        for (payload, 0..) |value, index| {
            const at = target +% @as(u32, @intCast(index));
            const next = self.byte(at) & value;
            if (next == window.erased) continue;
            try self.written.put(at, next);
        }
    }

    pub fn reset(self: *Cells) void {
        self.written.clearRetainingCapacity();
    }
};

const otp = @This();

test "the window is HUM Table 59.15's range and nothing either side of it" {
    try std.testing.expect(otp.window.holds(otp.window.lo, 1));
    try std.testing.expect(otp.window.holds(otp.window.hi, 1));
    try std.testing.expect(!otp.window.holds(otp.window.lo - 1, 1));
    try std.testing.expect(!otp.window.holds(otp.window.hi + otp.window.program_bytes, 1));
    // The address ra8_flash_extra_mram_write used to target: not on this part.
    try std.testing.expect(!otp.window.holds(0x2700_0000, 16));
}

test "Program targets are the sparse Table 59.15 addresses" {
    const targets = [_]u32{
        0x02E0_7600,
        0x02E0_7610,
        0x02E0_7690,
        0x02E0_76A0,
        0x02E0_76F0,
        0x02E1_7700,
        0x02E1_7770,
        0x02E1_7780,
        0x02E1_77F0,
        0x02E1_7900,
        0x02E1_7910,
        0x02E1_7920,
        0x02E1_7930,
        0x02E1_7950,
        0x02E1_79F0,
    };
    for (targets) |target| {
        try std.testing.expect(otp.window.holds(target, otp.window.program_bytes));
    }
    try std.testing.expect(!otp.window.holds(0x02E0_7700, 16));
    try std.testing.expect(!otp.window.holds(0x02E0_7840, 16));
    try std.testing.expect(!otp.window.holds(0x02E0_9600, 16));
    try std.testing.expect(!otp.window.holds(0x02E1_76F0, 16));
    try std.testing.expect(!otp.window.holds(0x02E1_7800, 16));
    try std.testing.expect(!otp.window.holds(0x02E1_7940, 16));
    try std.testing.expect(otp.window.holdsByte(0x02E0_76FF));
    try std.testing.expect(otp.window.holdsByte(0x12E1_77FF));
    try std.testing.expect(!otp.window.holdsByte(0x02E0_7700));
    try std.testing.expect(!otp.window.holdsByte(0x02E0_7840));
    try std.testing.expect(!otp.window.holdsByte(0x02E1_7800));
    try std.testing.expect(!otp.window.holdsByte(0x02E1_7940));
}

test "a Program command is one aligned 16-byte target unit" {
    try std.testing.expect(!otp.window.holds(otp.window.lo + 1, 1));
    try std.testing.expect(!otp.window.holds(otp.window.lo, otp.window.program_bytes + 1));
}

test "an unprogrammed cell reads erased and the store holds nothing" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try std.testing.expectEqual(otp.window.erased, cells.byte(otp.window.lo));
    try std.testing.expectEqual(@as(u32, 0), cells.live());
}

test "a program lands and is held" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try cells.program(otp.window.lo, &.{ 0x0F, 0x33 });
    try std.testing.expectEqual(@as(u8, 0x0F), cells.byte(otp.window.lo));
    try std.testing.expectEqual(@as(u8, 0x33), cells.byte(otp.window.lo + 1));
    try std.testing.expectEqual(@as(u32, 2), cells.live());
}

test "a program of the erased value holds no cell" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try cells.program(otp.window.lo, &.{0xFF});
    try std.testing.expectEqual(@as(u32, 0), cells.live());
}

test "clearing further bits is not a rewrite in non-ECC OTP" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    const pbps_sec: u32 = 0x02E1_7700;
    try std.testing.expect(!otp.window.hasEcc(pbps_sec));
    try cells.program(pbps_sec, &.{0x3F});
    try std.testing.expect(!cells.rewrites(pbps_sec, &.{0x0F}));
}

test "reprogramming different data in ECC-protected OTP is a rewrite even when clearing bits" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try std.testing.expect(otp.window.hasEcc(otp.window.lo));
    try std.testing.expect(otp.window.hasEcc(0x02E0_76A0));
    try cells.program(otp.window.lo, &.{0x3F});
    try std.testing.expect(cells.rewrites(otp.window.lo, &.{0x0F}));
    try std.testing.expect(!cells.rewrites(otp.window.lo, &.{0x3F}));
}

test "Non-Secure PBPS alias maps to canonical Secure address" {
    try std.testing.expect(otp.window.holds(0x12E1_7780, 16));
    try std.testing.expect(otp.window.holds(0x12E1_77F0, 16));
    try std.testing.expectEqual(@as(u32, 0x02E1_7780), otp.window.canonical(0x12E1_7780));
    try std.testing.expectEqual(@as(u32, 0x02E1_77FC), otp.window.canonical(0x12E1_77FC));
    try std.testing.expectEqual(@as(u32, 0x02E1_77FF), otp.window.canonical(0x12E1_77FF));
}

test "asking for a bit back is a rewrite" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try cells.program(otp.window.lo, &.{0x0F});
    try std.testing.expect(cells.rewrites(otp.window.lo, &.{0xFF}));
    try std.testing.expect(cells.rewrites(otp.window.lo, &.{0x1F}));
}

test "a rewrite is spotted anywhere in the payload" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try cells.program(otp.window.lo + 3, &.{0x00});
    try std.testing.expect(cells.rewrites(otp.window.lo, &.{ 0xFF, 0xFF, 0xFF, 0x01 }));
}

test "a program only clears bits" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try cells.program(otp.window.lo, &.{0x3C});
    try cells.program(otp.window.lo, &.{0x0F});
    try std.testing.expectEqual(@as(u8, 0x0C), cells.byte(otp.window.lo));
}

test "reset gives back a blank option memory" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try cells.program(otp.window.lo, &.{0x00});
    cells.reset();
    try std.testing.expectEqual(otp.window.erased, cells.byte(otp.window.lo));
    try std.testing.expectEqual(@as(u32, 0), cells.live());
}

test "byte and readHalfword resolve the Non-Secure PBPS alias and avoid u32 wrap panics" {
    var cells = otp.Cells.init(std.testing.allocator);
    defer cells.deinit();

    try cells.program(0x12E1_7780, &.{ 0x34, 0x12 });
    try std.testing.expectEqual(@as(u8, 0x34), cells.byte(0x02E1_7780));
    try std.testing.expectEqual(@as(u8, 0x34), cells.byte(0x12E1_7780));
    try std.testing.expectEqual(@as(u16, 0x1234), cells.readHalfword(0x12E1_7780));
    try std.testing.expectEqual(@as(u16, 0xFFFF), cells.readHalfword(0xFFFF_FFFF));
    try std.testing.expect(otp.window.holdsCanonicalByte(0x02E1_7780));
    try std.testing.expect(!otp.window.holdsCanonicalByte(0x12E1_7780));
}
