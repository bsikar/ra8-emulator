//! Code-MRAM program-control page (`R_MRMS + 0x3000`, `0x4013_F000`): keyed
//! programming gates (`MRCPC0`, `MRCPC1`), block protection (`MRCBPROT0`,
//! `MRCBPROT1`), write-buffer flush (`MRCFLR`), status (`MRCPS`), interrupt
//! enable (`MRCPAEINT`), and program error address (`MRCPEA`) per RA8D2/RA8P1
//! HUM Ch 59.5.32-59.5.39.
//!
//! Guest stores to Code-MRAM (`0x0200_0000` / `0x1200_0000`) are gated through
//! `Page.allowStore`:
//! - Non-Secure alias writes (`0x1200_0000..0x1210_0000`) require `MRCPC0`
//!   enabled (`0x8601`) and `MRCBPROT0` unlocked (`0x8801`, unlocked at reset
//!   so firmware following the Renesas sequence succeeds until it explicitly
//!   engages block protection via `0x8800`).
//! - Secure window writes (`0x0200_0000..0x0210_0000`) require either the
//!   Non-Secure (`MRCPC0` + `MRCBPROT0`) or Secure (`MRCPC1` + `MRCBPROT1`)
//!   gate to be enabled and unlocked.
//! - Illegal guest stores leave Code-MRAM untouched, latch `MRCPS.PRGERRC`
//!   (bit 0) and `MRCPEA` (first offending address while `PRGERRC` is clear),
//!   and increment `blocked_writes`.
//! - Accepted guest stores mark the write buffer pending (clearing
//!   `MRCPS.ABUFEMP`), which is restored when firmware pulses keyed `MRCFLR`
//!   (`0xC301`). `MRCFLR` is self-clearing and always reads zero.
//! - All keyed 16-bit registers require a halfword or word store starting at
//!   byte 0 carrying the exact key byte in bits `[15:8]`; the key never reads
//!   back. Unkeyed or narrow writes are dropped and counted.
const std = @import("std");

const Initiator = @import("../../core/cpu/memory/initiator.zig").Initiator;
const lanes = @import("../lanes.zig");
const memmap = @import("../../core/memmap.zig");

const chip_root = @import("../../root.zig");

/// The R_MRMS 0x3000 page: the code-MRAM program-control window.
pub const page = struct {
    pub const base: u32 = 0x4013_F000;
    pub const span: u32 = 0x100;
    /// MRCPC0: Code MRAM Program Control Register (Non-Secure), 16-bit, key 0x86.
    pub const off_mrcpc0: u32 = 0x00;
    /// MRCPC1: Code MRAM Program Control Register for Secure, 16-bit, key 0x68.
    pub const off_mrcpc1: u32 = 0x04;
    /// MRCBPROT0: Code MRAM Block Protection Register (Non-Secure), 16-bit, key 0x88.
    pub const off_mrcbprot0: u32 = 0x08;
    /// MRCBPROT1: Code MRAM Block Protection Register for Secure, 16-bit, key 0x44.
    pub const off_mrcbprot1: u32 = 0x0C;
    /// MRCPS: Code MRAM Program Status.
    pub const off_mrcps: u32 = 0x10;
    /// MRCPAEINT: Code MRAM Program Access Error Interrupt Enable.
    pub const off_mrcpaeint: u32 = 0x14;
    /// MRCPEA: Code MRAM Program Error Address (read-only).
    pub const off_mrcpea: u32 = 0x18;
    /// MRCFLR: Code MRAM Flush Register, 16-bit, key 0xC3 (self-clearing).
    pub const off_mrcflr: u32 = 0x30;
    /// ABUFEMP set; PRGBSYC, ABUFFULL and the error bits clear.
    pub const ready: u32 = 0x20;
};

/// Upper-byte write keys for the 16-bit keyed code-MRAM control registers.
pub const key = struct {
    pub const mask: u32 = 0xFF00;
    pub const mrcpc0: u32 = 0x8600;
    pub const mrcpc1: u32 = 0x6800;
    pub const mrcbprot0: u32 = 0x8800;
    pub const mrcbprot1: u32 = 0x4400;
    pub const mrcflr: u32 = 0xC300;
};

/// Bit definitions for the code-MRAM program-control registers.
pub const bit = struct {
    pub const enable: u32 = 0x0001;
    pub const unlock: u32 = 0x0001;
    pub const flush: u32 = 0x0001;
    pub const prgerrc: u8 = 0x01;
    pub const eccerrc: u8 = 0x02;
    pub const mrcps_errors: u8 = 0x03;
    pub const abufemp: u32 = 0x20;
    pub const abuffull: u32 = 0x40;
    pub const prgbsyc: u32 = 0x80;
    pub const mrcaeie: u8 = 0x80;
};

const words: usize = page.span / 4;

pub const Page = struct {
    /// Unmodelled offsets on the page remain word-addressed shadows.
    shadow: [words]u32 = @splat(0),
    /// MRCPC0.MRCPEN: Non-Secure Code-MRAM programming gate enable.
    mrcpc0: bool = false,
    /// MRCPC1.MRCPSEN: Secure Code-MRAM programming gate enable.
    mrcpc1: bool = false,
    /// MRCBPROT0.BCPROT0: Non-Secure block protection unlocked (`1` = unlocked, `0` = locked).
    mrcbprot0: bool = true,
    /// MRCBPROT1.BCPROT1: Secure block protection unlocked (`1` = unlocked, `0` = locked).
    mrcbprot1: bool = true,
    /// MRCPAEINT.MRCAEIE (bit 7).
    mrcpaeint: u8 = 0,
    /// Latched W1C error flags in MRCPS (PRGERRC | ECCERRC).
    mrcps_errors: u8 = 0,
    /// True after an accepted Code-MRAM store until flushed via keyed MRCFLR.
    buf_pending: bool = false,
    /// MRCPEA: latched address of the first illegal Code-MRAM store while PRGERRC was clear.
    mrcpea: u32 = 0,
    /// Refused stores to read-only status/address registers (MRCPS non-W1C, MRCPEA).
    refused: u32 = 0,
    /// Keyed control stores carrying a missing or wrong key byte.
    keyless: u32 = 0,
    /// Keyed control stores narrower than 16 bits or starting at byte 1.
    narrow_writes: u32 = 0,
    /// Valid keyed MRCFLR flush commands executed.
    flushes: u32 = 0,
    /// Guest Code-MRAM writes blocked by closed program gate or active block protection.
    blocked_writes: u32 = 0,

    pub fn quiet(self: *const Page) bool {
        return self.refused == 0 and self.keyless == 0 and
            self.narrow_writes == 0 and self.blocked_writes == 0;
    }

    pub fn status(self: *const Page) u32 {
        const empty: u32 = if (self.buf_pending) 0 else bit.abufemp;
        return empty | @as(u32, self.mrcps_errors);
    }

    pub fn read(self: *const Page, address: u32, width: u3) u32 {
        const at = address -% page.base;
        if (at >= page.span) return 0;
        const word = lanes.word(at);
        const byte = lanes.lane(at);
        const raw: u32 = switch (word) {
            page.off_mrcpc0 => @intFromBool(self.mrcpc0),
            page.off_mrcpc1 => @intFromBool(self.mrcpc1),
            page.off_mrcbprot0 => @intFromBool(self.mrcbprot0),
            page.off_mrcbprot1 => @intFromBool(self.mrcbprot1),
            page.off_mrcps => self.status(),
            page.off_mrcpaeint => self.mrcpaeint,
            page.off_mrcpea => self.mrcpea,
            page.off_mrcflr => 0,
            else => self.shadow[at / 4],
        };
        return lanes.part(raw, byte, width);
    }

    pub fn write(self: *Page, address: u32, width: u3, value: u32) void {
        const at = address -% page.base;
        if (at >= page.span) return;
        const word = lanes.word(at);
        const byte = lanes.lane(at);
        switch (word) {
            page.off_mrcpc0 => self.writeKeyedFlag(&self.mrcpc0, key.mrcpc0, byte, width, value),
            page.off_mrcpc1 => self.writeKeyedFlag(&self.mrcpc1, key.mrcpc1, byte, width, value),
            page.off_mrcbprot0 => self.writeKeyedFlag(&self.mrcbprot0, key.mrcbprot0, byte, width, value),
            page.off_mrcbprot1 => self.writeKeyedFlag(&self.mrcbprot1, key.mrcbprot1, byte, width, value),
            page.off_mrcps => self.writeMrcps(byte, width, value),
            page.off_mrcpaeint => if (byte == 0) {
                self.mrcpaeint = @truncate(value & bit.mrcaeie);
            },
            page.off_mrcpea => self.refused +%= 1,
            page.off_mrcflr => self.writeMrcflr(byte, width, value),
            else => {
                const idx = at / 4;
                self.shadow[idx] = lanes.merge(self.shadow[idx], byte, width, value);
            },
        }
    }

    /// Gate a guest store (`initiator != .none`) to Code-MRAM (`0x0200_0000`
    /// or Non-Secure alias `0x1200_0000`). Returns `true` if allowed to commit.
    pub fn allowStore(self: *Page, initiator: Initiator, address: u32, len: usize) bool {
        _ = initiator;
        if (len == 0) return true;
        const is_ns_alias = address >= memmap.ns_mram_base and address < memmap.ns_mram_end;
        const ns_open = self.mrcpc0 and self.mrcbprot0;
        const sec_open = self.mrcpc1 and self.mrcbprot1;
        const allowed = if (is_ns_alias) ns_open else (ns_open or sec_open);
        if (allowed) {
            self.buf_pending = true;
            return true;
        }
        if ((self.mrcps_errors & bit.prgerrc) == 0) {
            self.mrcpea = address;
        }
        self.mrcps_errors |= bit.prgerrc;
        self.blocked_writes +%= 1;
        return false;
    }

    fn writeKeyedFlag(
        self: *Page,
        target: *bool,
        expected_key: u32,
        byte: u32,
        width: u3,
        value: u32,
    ) void {
        if (byte >= 2) return;
        if (byte != 0 or width < 2) {
            self.narrow_writes +%= 1;
            return;
        }
        const half = value & 0xFFFF;
        if ((half & key.mask) != expected_key) {
            self.keyless +%= 1;
            return;
        }
        target.* = (half & bit.enable) != 0;
    }

    fn writeMrcflr(self: *Page, byte: u32, width: u3, value: u32) void {
        if (byte >= 2) return;
        if (byte != 0 or width < 2) {
            self.narrow_writes +%= 1;
            return;
        }
        const half = value & 0xFFFF;
        if ((half & key.mask) != key.mrcflr) {
            self.keyless +%= 1;
            return;
        }
        if ((half & bit.flush) != 0) {
            self.buf_pending = false;
            self.flushes +%= 1;
        }
    }

    fn writeMrcps(self: *Page, byte: u32, width: u3, value: u32) void {
        const carried = value & lanes.named(byte, width);
        const errs: u32 = bit.mrcps_errors;
        if (byte == 0 and (carried & ~errs) == 0 and (carried & errs) != 0) {
            self.mrcps_errors &= ~@as(u8, @truncate(carried & errs));
            return;
        }
        self.refused +%= 1;
    }
};

const code = @This();

const mram = chip_root.periph.mram;
const test_BoardBus = chip_root.core.cpu.board_bus.BoardBus;
const test_FastBus = chip_root.core.cpu.memory.tlb.FastBus;
const test_Guest = chip_root.core.cpu.memory.guest.Guest;
const test_GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;
const test_Store = chip_root.core.cpu.memory.store.Store;
const test_registry = chip_root.periph.registry;

const test_page = code.page;

const mrcpc0 = test_page.base + test_page.off_mrcpc0;
const mrcpc1 = test_page.base + test_page.off_mrcpc1;
const mrcbprot0 = test_page.base + test_page.off_mrcbprot0;
const mrcbprot1 = test_page.base + test_page.off_mrcbprot1;
const mrcps = test_page.base + test_page.off_mrcps;
const mrcpaeint = test_page.base + test_page.off_mrcpaeint;
const mrcpea = test_page.base + test_page.off_mrcpea;
const mrcflr = test_page.base + test_page.off_mrcflr;
const shadow_word = test_page.base + 0x40;

test "MRCPS reads idle and ready on reset" {
    var unit = code.Page{};
    try std.testing.expectEqual(test_page.ready, unit.read(mrcps, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc0, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc1, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcbprot0, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcbprot1, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcflr, 2));
}

test "keyed writes update MRCPC0/1 and MRCBPROT0/1 and strip key bits on readback" {
    var unit = code.Page{};

    unit.write(mrcpc0, 2, 0x8601);
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcpc0, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc0 + 1, 1));
    unit.write(mrcpc0, 4, 0x8600);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc0, 2));

    unit.write(mrcpc1, 2, 0x6801);
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcpc1, 2));
    unit.write(mrcpc1, 2, 0x6800);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc1, 2));

    unit.write(mrcbprot0, 2, 0x8800);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcbprot0, 2));
    unit.write(mrcbprot0, 2, 0x8801);
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcbprot0, 2));

    unit.write(mrcbprot1, 2, 0x4400);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcbprot1, 2));
    unit.write(mrcbprot1, 2, 0x4401);
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcbprot1, 2));

    try std.testing.expect(unit.quiet());
}

test "unkeyed and narrow writes to keyed controls are rejected and counted" {
    var unit = code.Page{};

    unit.write(mrcpc0, 2, 0x0001);
    unit.write(mrcpc1, 2, 0x8601);
    unit.write(mrcbprot0, 2, 0x4400);
    unit.write(mrcbprot1, 2, 0x8800);
    unit.write(mrcflr, 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 5), unit.keyless);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc0, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc1, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcbprot0, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcbprot1, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.flushes);

    unit.write(mrcpc0, 1, 0x01);
    unit.write(mrcpc0 + 1, 1, 0x86);
    unit.write(mrcbprot0, 1, 0x00);
    unit.write(mrcflr, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 4), unit.narrow_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpc0, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.read(mrcbprot0, 2));
    try std.testing.expect(!unit.quiet());
}

test "MRCFLR is self-clearing and restores ABUFEMP only with key 0xC3" {
    var unit = code.Page{};
    unit.write(mrcpc0, 2, 0x8601);
    try std.testing.expect(unit.allowStore(.cpu0, memmap.mram_base, 4));
    try std.testing.expect(unit.buf_pending);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcps, 1));

    unit.write(mrcflr, 2, 0x0001);
    try std.testing.expect(unit.buf_pending);
    try std.testing.expectEqual(@as(u32, 1), unit.keyless);

    unit.write(mrcflr, 2, 0xC300);
    try std.testing.expect(unit.buf_pending);
    try std.testing.expectEqual(@as(u32, 0), unit.flushes);

    unit.write(mrcflr, 2, 0xC301);
    try std.testing.expect(!unit.buf_pending);
    try std.testing.expectEqual(@as(u32, 1), unit.flushes);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcflr, 2));
    try std.testing.expectEqual(test_page.ready, unit.read(mrcps, 1));
}

test "MRCPS W1C clears PRGERRC while read-only stores are refused and counted" {
    var unit = code.Page{};

    try std.testing.expect(!unit.allowStore(.cpu0, memmap.mram_base + 0x100, 4));
    try std.testing.expectEqual(test_page.ready | code.bit.prgerrc, unit.read(mrcps, 1));
    try std.testing.expectEqual(memmap.mram_base + 0x100, unit.read(mrcpea, 4));

    try std.testing.expect(!unit.allowStore(.cpu0, memmap.mram_base + 0x200, 4));
    try std.testing.expectEqual(memmap.mram_base + 0x100, unit.read(mrcpea, 4));

    unit.write(mrcpea, 4, 0);
    unit.write(mrcps, 4, 0xFFFF_FFFF);
    unit.write(mrcps + 3, 1, 0xAA);
    unit.write(mrcps + 1, 2, 0xBEEF);
    try std.testing.expectEqual(@as(u32, 4), unit.refused);
    try std.testing.expectEqual(test_page.ready | code.bit.prgerrc, unit.read(mrcps, 1));

    unit.write(mrcps, 1, code.bit.mrcps_errors);
    try std.testing.expectEqual(@as(u32, 4), unit.refused);
    try std.testing.expectEqual(test_page.ready, unit.read(mrcps, 1));

    try std.testing.expect(!unit.allowStore(.cpu0, memmap.mram_base + 0x300, 4));
    try std.testing.expectEqual(memmap.mram_base + 0x300, unit.read(mrcpea, 4));
}

test "MRCPAEINT masks to MRCAEIE and unmodelled shadow words merge narrowly" {
    var unit = code.Page{};
    unit.write(mrcpaeint, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, code.bit.mrcaeie), unit.read(mrcpaeint, 1));
    unit.write(mrcpaeint, 1, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcpaeint, 1));

    unit.write(shadow_word, 4, 0x1122_3344);
    unit.write(shadow_word + 1, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x1122_FF44), unit.read(shadow_word, 4));
    try std.testing.expectEqual(@as(u32, 0x22), unit.read(shadow_word + 2, 1));
    try std.testing.expectEqual(@as(u32, 0x1122), unit.read(shadow_word + 2, 2));
    try std.testing.expect(unit.quiet());
}

test "a narrow read of MRCPS answers the part of ready it names" {
    var unit = code.Page{};
    try std.testing.expectEqual(test_page.ready, unit.read(mrcps, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mrcps + 1, 1));
}

test "an access past the page answers zero and files nothing" {
    var unit = code.Page{};
    unit.write(test_page.base + test_page.span, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_page.base + test_page.span, 4));
    try std.testing.expect(unit.quiet());
}

test "a quiet page has refused nothing" {
    var unit = code.Page{};
    try std.testing.expect(unit.quiet());
    unit.write(mrcps, 4, 0);
    try std.testing.expect(!unit.quiet());
}

test "the block on the bus carries the page's own refusal" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    const block = unit.codeBlock();
    try std.testing.expectEqual(test_page.base, block.base);
    try std.testing.expect(unit.quiet());
    block.writeFn(block.context, mrcps, 4, 0x20);
    try std.testing.expectEqual(@as(u32, 1), unit.code.refused);
    try std.testing.expect(!unit.quiet());
    try std.testing.expectEqual(test_page.ready, block.readFn(block.context, mrcps, 4));
}

fn testReadByte(view: anytype, address: u32) !u8 {
    var b: [1]u8 = undefined;
    try view.read(address, &b);
    return b[0];
}

fn testWriteByte(view: anytype, address: u32, value: u8) !void {
    try view.write(address, &.{value});
}

fn testWriteHalf(view: anytype, address: u32, value: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, value, .little);
    try view.write(address, &b);
}

test "Code-MRAM guest writes are gated across Store, BoardBus, DirectMemory, and FastBus" {
    var store = try test_Store.init(null);
    defer store.deinit();
    var pbus = test_registry.Bus.init(std.testing.allocator);
    defer pbus.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    const loader: test_Guest = .{ .store = &store };
    try unit.attach(&pbus, loader);

    const target_s: u32 = memmap.mram_base + 0x1000;
    const target_ns: u32 = memmap.ns_mram_base + 0x1000;
    try loader.program(target_s, &.{ 0xAA, 0xBB, 0xCC, 0xDD });
    try std.testing.expectEqual(@as(u32, 0xDDCC_BBAA), try loader.readWord(target_s));
    try std.testing.expectEqual(test_page.ready, pbus.read(mrcps, 1));
    try std.testing.expect(unit.code.quiet());

    try loader.writeWord(target_s + 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try loader.readWord(target_s + 4));
    try std.testing.expectEqual(test_page.ready, pbus.read(mrcps, 1));

    const cpu0_guest = loader.asInitiator(.cpu0);
    var board_bus: test_BoardBus = .{
        .memory = test_GuestBus.of(&cpu0_guest, true),
        .periph = &pbus,
    };
    var fast_bus = test_FastBus.init(board_bus.view(), &store, .cpu0, null, null);
    const view = fast_bus.view();

    try view.writeWord(target_s, 0x1111_2222);
    try std.testing.expectEqual(@as(u32, 0xDDCC_BBAA), try view.readWord(target_s));
    try std.testing.expectEqual(@as(u8, test_page.ready | code.bit.prgerrc), try testReadByte(view, mrcps));
    try std.testing.expectEqual(target_s, try view.readWord(mrcpea));
    try std.testing.expectEqual(@as(u32, 1), unit.code.blocked_writes);

    try testWriteByte(view, mrcps, code.bit.mrcps_errors);
    try std.testing.expectEqual(@as(u8, test_page.ready), try testReadByte(view, mrcps));

    try testWriteHalf(view, mrcpc0, 0x8601);
    try view.writeWord(target_s, 0xCAFE_BABE);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try view.readWord(target_s));
    try std.testing.expectEqual(@as(u8, 0), try testReadByte(view, mrcps));
    try testWriteHalf(view, mrcflr, 0xC301);
    try std.testing.expectEqual(@as(u8, test_page.ready), try testReadByte(view, mrcps));
    try std.testing.expectEqual(@as(u16, 0), try view.readHalf(mrcflr));
    try testWriteHalf(view, mrcpc0, 0x8600);

    try testWriteHalf(view, mrcbprot0, 0x8800);
    try testWriteHalf(view, mrcpc0, 0x8601);
    try view.writeWord(target_s, 0x0000_0000);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try view.readWord(target_s));
    try std.testing.expectEqual(@as(u8, test_page.ready | code.bit.prgerrc), try testReadByte(view, mrcps));
    try std.testing.expectEqual(target_s, try view.readWord(mrcpea));
    try testWriteByte(view, mrcps, code.bit.prgerrc);

    try testWriteHalf(view, mrcbprot0, 0x8801);
    try view.writeWord(target_ns, 0x55AA_55AA);
    try std.testing.expectEqual(@as(u32, 0x55AA_55AA), try view.readWord(target_s));
    try testWriteHalf(view, mrcflr, 0xC301);
    try testWriteHalf(view, mrcpc0, 0x8600);

    try testWriteHalf(view, mrcpc1, 0x6801);
    try view.writeWord(target_ns, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0x55AA_55AA), try view.readWord(target_s));
    try std.testing.expectEqual(@as(u8, test_page.ready | code.bit.prgerrc), try testReadByte(view, mrcps));
    try std.testing.expectEqual(target_ns, try view.readWord(mrcpea));
    try testWriteByte(view, mrcps, code.bit.prgerrc);

    try view.writeWord(target_s, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), try view.readWord(target_s));
    try testWriteHalf(view, mrcflr, 0xC301);

    try testWriteHalf(view, mrcbprot1, 0x4400);
    try view.writeWord(target_s, 0x9999_9999);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), try view.readWord(target_s));
    try std.testing.expectEqual(@as(u8, test_page.ready | code.bit.prgerrc), try testReadByte(view, mrcps));
}
