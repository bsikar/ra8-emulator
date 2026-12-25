//! CRC: the calculator the firmware's own checksum has to agree with.
//!
//! The RA8D2 CRC unit lives at 0x4031_0000 (HUM Ch 48, ra8_crc_regs.h) and is
//! one running remainder fed a byte at a time. Until now it fell through to the
//! sparse register file, and a sparse cell cannot be a CRC: `crc_demo` in the C
//! tree printed `hw=00000000 ... match=N`, because a read of CRCDOR returned a
//! constant instead of the fold of everything written to CRCDIR. A checksum
//! that disagrees with its own software reference is worse than no checksum, so
//! this models the unit exactly, ported from board_periph_crc.c on dev.
//!
//!   CRCCR0 (+0x00, 8b)  GPS[2:0] polynomial select, LMS bit order, DORCLR
//!   CRCCR1 (+0x01, 8b)  snoop control, shadowed only
//!   CRCDIR (+0x04)      write-only data in: every byte of the access is folded
//!   CRCDOR (+0x08, 32b) the running remainder, readable and seedable
//!
//! Bit order follows the RA8D2 polynomial definitions rather than a flag: the
//! CRC-32, CRC-32C and CRC-16 modes fold LSB-first, CRC-8 and CRC-CCITT fold
//! MSB-first. The unit applies no seed and no final XOR, so a driver doing
//! CRC-32 pre-seeds CRCDOR with 0xFFFF_FFFF and inverts the readback itself;
//! that is why CRCDOR is writable here.
//!
//! DORCLR IS A COMMAND, NOT A SETTING. CRCCR0 bit 7 clears CRCDOR and
//! auto-clears itself; ra8_crc_regs.h calls it write-only and ra8_crc.c says
//! so twice, once in its own header and once at `ra8_crc_reset`, which does
//! `CRCCR0 = CRCCR0 | DORCLR` precisely because the read gives the bit back
//! as zero. dev stores the whole byte, so the first `ra8_crc_init` leaves
//! bit 7 standing in the shadow for the rest of the run: `ra8_crc_get_status`
//! then answers 0x84 for a CRC-32 unit, and worse, every later
//! read-modify-write of CRCCR0 carries the stale bit back in and wipes the
//! running remainder. `ra8_crc_set_bit_order` is exactly that shape, so a
//! bit-order change mid-calculation silently restarts the CRC here and does
//! not on the bench. The bit is read out of the value the store carries,
//! acted on, counted, and never kept.
//! The width of the access is the feed width, which is the one thing a byte
//! model has to get right: a 32-bit store to CRCDIR folds four bytes LSB-first,
//! the order ra8_crc's word packing produces, and an 8-bit store folds one.

const std = @import("std");

const periph = @import("registry.zig");

const chip_root = @import("../root.zig");

/// CRC geometry (HUM Ch 48). The Non-secure alias is folded onto this base by
/// the bus before anything here sees it.
pub const win_base: u32 = 0x4031_0000;
pub const win_span: u32 = 0x20;

const off_cr0: u32 = 0x00;
const off_cr1: u32 = 0x01;
const off_dir: u32 = 0x04;
const off_dor: u32 = 0x08;

const gps_mask: u8 = 0x07;
const dorclr: u8 = 0x80;

/// CRCCR0.GPS encodings.
const Gps = enum(u8) {
    none = 0,
    crc8 = 1,
    crc16 = 2,
    ccitt = 3,
    crc32 = 4,
    crc32c = 5,
    _,
};

/// Reflected (LSB-first) polynomials.
const poly_16_refl: u32 = 0x0000_A001;
const poly_32_refl: u32 = 0xEDB8_8320;
const poly_32c_refl: u32 = 0x82F6_3B78;
/// MSB-first polynomials.
const poly_8_fwd: u32 = 0x0000_0007;
const poly_ccitt_fwd: u32 = 0x0000_1021;

fn buildReflectedTable(comptime poly: u32) [256]u32 {
    @setEvalBranchQuota(8192);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*slot, idx| {
        var value: u32 = @intCast(idx);
        for (0..8) |_| {
            value = if (value & 1 != 0) (value >> 1) ^ poly else value >> 1;
        }
        slot.* = value;
    }
    return table;
}

fn buildForwardTable(comptime poly: u32, comptime width: u5) [256]u32 {
    @setEvalBranchQuota(8192);
    const top: u32 = @as(u32, 1) << (width - 1);
    const keep: u32 = (@as(u32, 1) << width) - 1;
    var table: [256]u32 = undefined;
    for (&table, 0..) |*slot, idx| {
        var value: u32 = @as(u32, @intCast(idx)) << (width - 8);
        for (0..8) |_| {
            const carry = value & top != 0;
            value = (value << 1) & keep;
            if (carry) value ^= poly;
        }
        slot.* = value & keep;
    }
    return table;
}

const table_crc8 = buildForwardTable(poly_8_fwd, 8);
const table_crc16 = buildReflectedTable(poly_16_refl);
const table_ccitt = buildForwardTable(poly_ccitt_fwd, 16);
const table_crc32 = buildReflectedTable(poly_32_refl);
const table_crc32c = buildReflectedTable(poly_32c_refl);

inline fn foldByte(mode: Gps, dor: u32, byte: u8) u32 {
    return switch (mode) {
        .crc8 => table_crc8[(dor ^ byte) & 0xFF],
        .crc16 => table_crc16[(dor ^ byte) & 0xFF] ^ (dor >> 8),
        .ccitt => (table_ccitt[((dor >> 8) ^ byte) & 0xFF] ^ (dor << 8)) & 0xFFFF,
        .crc32 => table_crc32[(dor ^ byte) & 0xFF] ^ (dor >> 8),
        .crc32c => table_crc32c[(dor ^ byte) & 0xFF] ^ (dor >> 8),
        else => dor,
    };
}

/// The CRC unit: three registers and a byte counter, which is all of it.
fn foldWordReflected(table: *const [256]u32, init_dor: u32, width: u3, value: u32) u32 {
    var dor = init_dor;
    var v = value;
    var i: u3 = 0;
    while (i < width) : (i += 1) {
        dor = table[(dor ^ (v & 0xFF)) & 0xFF] ^ (dor >> 8);
        v >>= 8;
    }
    return dor;
}

pub const Crc = struct {
    cr0: u8 = 0,
    cr1: u8 = 0,
    dor: u32 = 0,
    bytes: u32 = 0,
    /// DORCLR pulses: stores to CRCCR0 that asked for the remainder back at
    /// zero. Counted because the bit leaves no trace in the shadow.
    cleared: u32 = 0,

    pub fn init() Crc {
        return .{};
    }

    pub fn gps(self: *const Crc) Gps {
        return @fromBackingInt(@intCast(self.cr0 & gps_mask));
    }

    /// Untouched units stay out of the end-of-run report.
    pub fn quiet(self: *const Crc) bool {
        return self.bytes == 0 and self.cleared == 0;
    }

    /// Fold one byte with whatever polynomial CRCCR0.GPS currently selects.
    /// GPS=0 selects nothing, and the hardware calculates nothing; the byte is
    /// still counted, because the firmware still fed it.
    pub fn feed(self: *Crc, byte: u8) void {
        self.dor = foldByte(self.gps(), self.dor, byte);
        self.bytes +|= 1;
    }

    /// A store to CRCCR0. DORCLR is spent here rather than kept: it clears
    /// the remainder and is dropped from the shadow, so a readback answers
    /// with the settings alone and a read-modify-write cannot re-pulse a bit
    /// nobody asked for again. The settings bits land whether or not the
    /// clear came with them, which is what makes `GPS | DORCLR` in one store
    /// select a polynomial and zero the remainder together.
    fn feedWord(self: *Crc, width: u3, value: u32) void {
        const count: u3 = @min(width, 4);
        if (count == 0) return;
        const mode = self.gps();
        var dor = self.dor;
        switch (mode) {
            .crc32 => dor = foldWordReflected(&table_crc32, dor, count, value),
            .crc32c => dor = foldWordReflected(&table_crc32c, dor, count, value),
            .crc16 => dor = foldWordReflected(&table_crc16, dor, count, value),
            else => {
                var i: u3 = 0;
                while (i < count) : (i += 1) {
                    dor = foldByte(mode, dor, @truncate(value >> (@as(u5, i) * 8)));
                }
            },
        }
        self.dor = dor;
        self.bytes +|= count;
    }

    pub fn control(self: *Crc, value: u8) void {
        self.cr0 = value & ~dorclr;
        if (value & dorclr == 0) return;
        self.dor = 0;
        self.cleared +|= 1;
    }

    pub fn read(self: *const Crc, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        if (address < win_base or address - win_base >= win_span) return 0;
        const offset = address - win_base;
        if (offset == off_cr0) return self.cr0;
        if (offset == off_cr1) return self.cr1;
        if (offset >= off_dor and offset < off_dor + 4) {
            // CRCDOR and its 16- and 8-bit aliases share +0x08: serve the byte
            // the access starts at, so a halfword read of +0x0A is the top half.
            const shift: u5 = @intCast((offset - off_dor) * 8);
            return trim(self.dor >> shift, width);
        }
        // CRCDIR is write-only, and nothing else in the window exists. Zero is
        // what silicon returns, and it beats the sparse file's alternating
        // stand-in: a driver polling here is reading a register that has no
        // value to give.
        return 0;
    }

    pub fn write(self: *Crc, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        if (address < win_base or address - win_base >= win_span) return;
        const offset = address - win_base;
        if (offset == off_cr0) {
            self.control(@truncate(value));
            return;
        }
        if (offset == off_cr1) {
            self.cr1 = @truncate(value);
            return;
        }
        if (offset == off_dir) {
            self.feedWord(width, value);
            return;
        }
        if (offset >= off_dor and offset < off_dor + 4) {
            const shift: u5 = @intCast((offset - off_dor) * 8);
            if (width >= 4 and offset == off_dor) {
                self.dor = value;
                return;
            }
            const window = trim(0xFFFF_FFFF, width) << shift;
            self.dor = (self.dor & ~window) | ((value << shift) & window);
        }
    }

    pub fn block(self: *Crc) periph.Block {
        return .{
            .name = "CRC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn trim(value: u32, width: u3) u32 {
    return switch (width) {
        1 => value & 0xFF,
        2 => value & 0xFFFF,
        else => value,
    };
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Crc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Crc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one CRC register, so a test or a later slice does not have
/// to do the arithmetic itself.
pub fn regAddress(offset: u32) u32 {
    return win_base + offset;
}

pub const reg_cr0 = off_cr0;
pub const reg_cr1 = off_cr1;
pub const reg_dir = off_dir;
pub const reg_dor = off_dor;

const test_periph = chip_root.periph.registry;

const mod = @This();

const test_Crc = mod.Crc;

const test_Gps = mod.Gps;

const test_dorclr = mod.dorclr;

const test_off_cr0 = mod.off_cr0;

const test_off_cr1 = mod.off_cr1;

const test_off_dir = mod.off_dir;

const test_off_dor = mod.off_dor;

const test_regAddress = mod.regAddress;

const check = "123456789";

fn feedSlice(unit: *test_Crc, bytes: []const u8) void {
    for (bytes) |byte| {
        unit.write(test_regAddress(test_off_dir), 1, byte);
    }
}

test "CRC-32 over the check string matches the standard remainder" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32));
    // The unit applies no seed: the driver pre-seeds CRCDOR and inverts the
    // readback, so the raw remainder here is the complement of 0xCBF4_3926.
    unit.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);
    feedSlice(&unit, check);
    try std.testing.expectEqual(@as(u32, 0x340B_C6D9), unit.read(test_regAddress(test_off_dor), 4));
    try std.testing.expectEqual(@as(u32, 0xCBF4_3926), unit.read(test_regAddress(test_off_dor), 4) ^ 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 9), unit.bytes);
}

test "CRC-32C uses the Castagnoli polynomial, not CRC-32" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32c));
    unit.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);
    feedSlice(&unit, check);
    try std.testing.expectEqual(@as(u32, 0xE306_9283), unit.read(test_regAddress(test_off_dor), 4) ^ 0xFFFF_FFFF);
}

test "the reflected and MSB-first modes each hit their standard check value" {
    var arc = test_Crc.init();
    arc.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc16));
    feedSlice(&arc, check);
    try std.testing.expectEqual(@as(u32, 0xBB3D), arc.read(test_regAddress(test_off_dor), 4));

    var ccitt = test_Crc.init();
    ccitt.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.ccitt));
    feedSlice(&ccitt, check);
    try std.testing.expectEqual(@as(u32, 0x31C3), ccitt.read(test_regAddress(test_off_dor), 4));

    var small = test_Crc.init();
    small.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc8));
    feedSlice(&small, check);
    try std.testing.expectEqual(@as(u32, 0xF4), small.read(test_regAddress(test_off_dor), 4));
}

test "a word feed folds four bytes LSB-first, the order the driver packs them" {
    var byte_fed = test_Crc.init();
    byte_fed.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32));
    byte_fed.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);
    feedSlice(&byte_fed, check);

    var word_fed = test_Crc.init();
    word_fed.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32));
    word_fed.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);
    word_fed.write(test_regAddress(test_off_dir), 4, 0x3433_3231); // "1234"
    word_fed.write(test_regAddress(test_off_dir), 4, 0x3837_3635); // "5678"
    word_fed.write(test_regAddress(test_off_dir), 1, '9');

    try std.testing.expectEqual(byte_fed.dor, word_fed.dor);
    try std.testing.expectEqual(@as(u32, 9), word_fed.bytes);
}

test "DORCLR clears the remainder and GPS=0 calculates nothing" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32));
    feedSlice(&unit, "abc");
    try std.testing.expect(unit.dor != 0);

    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32) | test_dorclr);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dor), 4));

    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.none));
    feedSlice(&unit, "abc");
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dor), 4));
    // The bytes still went in, even though nothing folded them.
    try std.testing.expectEqual(@as(u32, 6), unit.bytes);
}

test "CRCDOR is seedable byte by byte and reads back through its aliases" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_dor), 4, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(u32, 0xDD), unit.read(test_regAddress(test_off_dor), 1));
    try std.testing.expectEqual(@as(u32, 0xAABB), unit.read(test_regAddress(test_off_dor + 2), 2));

    unit.write(test_regAddress(test_off_dor + 1), 1, 0x11);
    try std.testing.expectEqual(@as(u32, 0xAABB_11DD), unit.read(test_regAddress(test_off_dor), 4));
    unit.write(test_regAddress(test_off_dor + 2), 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0x1234_11DD), unit.read(test_regAddress(test_off_dor), 4));
}

test "the control registers read back and CRCDIR reads zero" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, 0x04);
    unit.write(test_regAddress(test_off_cr1), 1, 0x80);
    try std.testing.expectEqual(@as(u32, 0x04), unit.read(test_regAddress(test_off_cr0), 1));
    try std.testing.expectEqual(@as(u32, 0x80), unit.read(test_regAddress(test_off_cr1), 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dir), 4));
    try std.testing.expect(unit.quiet());
}

test "the unit answers on the bus, in both windows, once it is ungated" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = test_Crc.init();
    try bus.add(unit.block());

    bus.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32));
    bus.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);
    bus.write(test_periph.ns_base + (test_regAddress(test_off_dir) - test_periph.base), 4, 0x3433_3231);
    bus.write(test_regAddress(test_off_dir), 4, 0x3837_3635);
    bus.write(test_regAddress(test_off_dir), 1, '9');
    try std.testing.expectEqual(@as(u32, 0xCBF4_3926), bus.read(test_regAddress(test_off_dor), 4) ^ 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
}

test "GPS is read back out of CRCCR0, masked to its three bits" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, 0xFD); // DORCLR set, LMS set, GPS=5
    try std.testing.expectEqual(test_Gps.crc32c, unit.gps());
    // Everything but DORCLR survives the store; DORCLR was spent on the way in.
    try std.testing.expectEqual(@as(u32, 0x7D), unit.read(test_regAddress(test_off_cr0), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.cleared);
}

test "DORCLR does not stay in the shadow, so a readback is the settings alone" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32) | test_dorclr);
    // ra8_crc_get_status reads the whole byte: 0x04 on the bench, not 0x84.
    try std.testing.expectEqual(@as(u32, 0x04), unit.read(test_regAddress(test_off_cr0), 1));
    try std.testing.expectEqual(test_Gps.crc32, unit.gps());
}

test "ra8_crc_reset's read-modify-write still clears, and keeps the polynomial" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32));
    unit.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);

    const readback: u8 = @truncate(unit.read(test_regAddress(test_off_cr0), 1));
    unit.write(test_regAddress(test_off_cr0), 1, readback | test_dorclr);

    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dor), 4));
    try std.testing.expectEqual(test_Gps.crc32, unit.gps());
    try std.testing.expectEqual(@as(u32, 1), unit.cleared);
}

test "a read-modify-write that does not name DORCLR leaves the remainder alone" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32) | test_dorclr);
    unit.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);

    // ra8_crc_set_bit_order: fold LMS in on top of whatever CRCCR0 reads.
    const readback: u8 = @truncate(unit.read(test_regAddress(test_off_cr0), 1));
    unit.write(test_regAddress(test_off_cr0), 1, readback | 0x40);

    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), unit.read(test_regAddress(test_off_dor), 4));
    try std.testing.expectEqual(@as(u32, 0x44), unit.read(test_regAddress(test_off_cr0), 1));
    // Only the init pulse was ever asked for.
    try std.testing.expectEqual(@as(u32, 1), unit.cleared);
}

test "a running remainder survives a bit-order store mid-calculation" {
    var straight = test_Crc.init();
    straight.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32) | test_dorclr);
    straight.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);
    feedSlice(&straight, check);

    var interrupted = test_Crc.init();
    interrupted.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32) | test_dorclr);
    interrupted.write(test_regAddress(test_off_dor), 4, 0xFFFF_FFFF);
    feedSlice(&interrupted, check[0..4]);
    const readback: u8 = @truncate(interrupted.read(test_regAddress(test_off_cr0), 1));
    interrupted.write(test_regAddress(test_off_cr0), 1, readback | 0x40);
    feedSlice(&interrupted, check[4..]);

    try std.testing.expectEqual(straight.dor, interrupted.dor);
    try std.testing.expectEqual(@as(u32, 9), interrupted.bytes);
}

test "a unit that only ever had its remainder cleared still reports" {
    var unit = test_Crc.init();
    try std.testing.expect(unit.quiet());
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32) | test_dorclr);
    try std.testing.expect(!unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.bytes);
}

test "crc ignores zero-width and out-of-window accesses and clamps wide CRCDIR writes" {
    var unit = test_Crc.init();
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc8));
    unit.write(test_regAddress(test_off_dor), 4, 0x1122_3344);
    unit.write(test_regAddress(test_off_dor), 0, 0xDEAD_BEEF);
    unit.write(test_regAddress(test_off_cr0), 0, test_dorclr);
    unit.write(mod.win_base - 4, 4, 0xFFFF_FFFF);
    unit.write(mod.win_base + mod.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x1122_3344), unit.dor);
    try std.testing.expectEqual(@as(u32, 0), unit.cleared);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dor), 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mod.win_base - 1, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mod.win_base + mod.win_span, 4));

    // Unaligned word write to CRCDOR+2 preserves low halfword.
    unit.write(test_regAddress(test_off_dor) + 2, 4, 0x0000_CAFE);
    try std.testing.expectEqual(@as(u32, 0xCAFE_3344), unit.dor);

    // Width > 4 on CRCDIR clamps cleanly to 4 bytes without u5 shift overflow.
    var ref = test_Crc.init();
    ref.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc8));
    ref.write(test_regAddress(mod.off_dir), 4, 0x0102_0304);
    var wide = test_Crc.init();
    wide.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc8));
    wide.write(test_regAddress(mod.off_dir), 7, 0x0102_0304);
    try std.testing.expectEqual(ref.dor, wide.dor);
    try std.testing.expectEqual(@as(u32, 4), wide.bytes);
}

test "crc saturates counters and wires pure peekFn" {
    var unit = test_Crc.init();
    unit.bytes = std.math.maxInt(u32) - 1;
    unit.cleared = std.math.maxInt(u32);
    unit.write(test_regAddress(test_off_cr0), 1, @backingInt(test_Gps.crc32) | test_dorclr);
    unit.write(test_regAddress(mod.off_dir), 4, 0xAABB_CCDD);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.bytes);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.cleared);
    try std.testing.expect(!unit.quiet());

    const blk = unit.block();
    const peek = blk.peekFn orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(unit.dor, peek(blk.context, test_regAddress(test_off_dor), 4));
}
