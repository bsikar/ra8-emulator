//! DOC: the Data Operation Circuit, so a hardware sum equals its own reference.
//!
//! The RA8D2 DOC lives at 0x4031_1000 (HUM Ch 57.2, ra8_hal/regs/doc.zig) and is one
//! accumulator with a comparator bolted to it. Until now it fell through to the
//! sparse register file, and a sparse cell cannot accumulate: `doc_demo`
//! chains an eight-entry add through the unit and compares the hardware
//! sum against a portable software sum, so DODSR0 reading back a stand-in
//! latched LED2 every run. The `RA8_OFF_TARGET` shortcut in ra8_hal/doc.zig that
//! computes the result in software is compiled out of the cross-target image
//! the emulator actually runs, so the genuine "write DODIR, read DODSR0" path
//! has to work.
//!
//!   DOCR   (+0x00, 8b)  OMS[1:0] mode, DOBW width, DCSEL[2:0] compare relation
//!   DOSR   (+0x04, 8b)  DOPCF, the latched carry / borrow / comparison flag
//!   DOSCR  (+0x08, 8b)  write DOPCFCL to clear the flag
//!   DODIR  (+0x0C)      write-only operand in: each write runs one operation
//!   DODSR0 (+0x10)      reference in, running result out, seedable
//!   DODSR1 (+0x14)      upper threshold, read by the two window relations
//!
//! One DODIR write is one operation, and DOCR.OMS picks which:
//!   add      DODSR0 += DODIR, masked to the DOBW width, DOPCF on carry out
//!   subtract DODSR0 -= DODIR, masked, DOPCF on borrow
//!   compare  DODSR0 is left alone, DOPCF latches when the relation holds,
//!            and which relation that is comes from DOCR.DCSEL: see
//!            compare.zig, which owns the six encodings and reads DODSR1
//!            as the upper bound for the two window ones.
//!
//! DOPCF latches: once set it stays set until DOSCR clears it, which is what
//! lets a driver run a whole block through the unit and check overflow once at
//! the end rather than after every operand.
//!
//! DODIR IS A DATA PORT, NOT A BAG OF ADDRESSABLE LANES. The store prong here
//! tested the offset for equality with DODIR's own address, so the window
//! behaved two different wrong ways at once. A BYTE store at +0x0C ran a whole
//! operation with the byte sitting at lane 0 as the entire operand, which in
//! 32-bit mode folds a result into DODSR0 out of an operand whose top three
//! bytes the firmware never wrote. And a store landing ANYWHERE ABOVE lane 0,
//! the halfword at +0x0E a driver taking a 32-bit operand over a 16-bit bus
//! writes second, matched nothing and fell off the end of the function: the
//! operand half vanished, no operation ran, and the run said nothing about
//! either. Here an access must start at lane 0 and be at least as wide as the
//! operand DOCR.DOBW selects; anything narrower carries no operation, is
//! refused and counted, and DODSR0 keeps what it had. The rule and what it
//! deliberately does not claim about silicon live in
//! src/chip/periph/doc/operand.zig.

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

const doc_compare = @import("compare.zig");
const dodir = @import("operand.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const operand = dodir;

/// The detection condition DOCR.DCSEL selects, in its own file.
pub const compare = doc_compare;

/// The rule deciding whether a store to DODIR carries a whole operand.
pub const input = dodir;

/// DOC geometry (HUM Ch 57.2). The Non-secure alias is folded onto this base
/// by the bus before anything here sees it.
pub const win_base: u32 = 0x4031_1000;
pub const win_span: u32 = 0x20;
/// DOC ICU event ID (HUM Table 14.5: DOC_INT / DOPCI).
pub const event_int: u16 = 0x36F;
pub const Due = Bounded(u16, 1);

pub const off_docr: u32 = 0x00;
pub const off_dosr: u32 = 0x04;
const off_doscr: u32 = 0x08;
pub const off_dodir: u32 = 0x0C;
pub const off_dodsr0: u32 = 0x10;
pub const off_dodsr1: u32 = 0x14;

const oms_mask: u8 = 0x03;
const dobw_32: u8 = 0x08;
pub const dopcf: u8 = 0x01;

/// DOCR.OMS: what a DODIR write does.
pub const Mode = enum(u8) {
    compare = 0,
    add = 1,
    subtract = 2,
    _,
};

/// The unit: two operand registers, a mode byte and a sticky flag.
pub const Doc = struct {
    docr: u8 = 0,
    flag: bool = false,
    dodsr0: u32 = 0,
    dodsr1: u32 = 0,
    ops: u32 = 0,
    /// Compares run under one of the two DODSR1 window relations.
    windows: u32 = 0,
    /// Stores to DODIR too narrow, or too high up, to carry an operand.
    narrow_writes: u32 = 0,
    irq_due: bool = false,

    pub fn init() Doc {
        return .{};
    }

    pub fn mode(self: *const Doc) Mode {
        return @fromBackingInt(@intCast(self.docr & oms_mask));
    }

    /// DOCR.DOBW picks the arithmetic width: clear is 16-bit, set is 32-bit.
    fn wideOperand(self: *const Doc) bool {
        return self.docr & dobw_32 != 0;
    }

    fn widthMask(self: *const Doc) u32 {
        return if (self.wideOperand()) 0xFFFF_FFFF else 0x0000_FFFF;
    }

    /// The detection condition a compare currently answers.
    pub fn relation(self: *const Doc) compare.Relation {
        return compare.Relation.of(self.docr);
    }

    /// Untouched units stay out of the end-of-run report.
    pub fn quiet(self: *const Doc) bool {
        return self.ops == 0 and self.narrow_writes == 0;
    }

    /// Stores to DODIR that could not carry an operand.
    pub fn refused(self: *const Doc) u32 {
        return self.narrow_writes;
    }

    /// A store to DODIR. One store is one operation and the operand moves
    /// whole, so an access that names only part of the register runs nothing:
    /// there is one input latch behind this address, not four lanes half an
    /// operand could wait in.
    fn store(self: *Doc, lane: u32, width: u3, value: u32) void {
        if (!dodir.carriedBy(lane, width, self.wideOperand())) {
            self.narrow_writes +|= 1;
            return;
        }
        self.apply(value);
    }

    /// Run one operation with `operand` as the DODIR value.
    pub fn apply(self: *Doc, value: u32) void {
        const mask = self.widthMask();
        const in = value & mask;
        const current = self.dodsr0 & mask;
        const was_flag = self.flag;
        switch (self.mode()) {
            .add => {
                // Widened on purpose: a 32-bit add that carries out of bit 31
                // wraps in a u32, so a 32-bit `sum & ~mask` check cannot fire
                // in 32-bit mode. Silicon latches DOPCF whenever the sum leaves
                // the selected width, so compute in u64 and check overflow.
                const sum = @as(u64, current) + @as(u64, in);
                if (sum & ~@as(u64, mask) != 0) self.flag = true;
                self.dodsr0 = @truncate(sum & mask);
            },
            .subtract => {
                if (in > current) self.flag = true;
                self.dodsr0 = (current -% in) & mask;
            },
            else => {
                // Compare leaves the accumulator alone; only the flag moves.
                // Which question is being asked is DOCR.DCSEL's to answer, and
                // the two window relations weigh the value against DODSR1 as
                // well as DODSR0.
                const condition = compare.Relation.of(self.docr);
                if (condition.windowed()) self.windows +|= 1;
                if (compare.hit(condition, in, current, self.dodsr1 & mask)) self.flag = true;
            },
        }
        if (!was_flag and self.flag) self.irq_due = true;
        self.ops +|= 1;
    }

    pub fn dueEvents(self: *Doc) Due {
        var due = Due{};
        if (self.irq_due) {
            self.irq_due = false;
            due.appendAssumeCapacity(event_int);
        }
        return due;
    }

    pub fn read(self: *const Doc, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        if (address < win_base or address - win_base >= win_span) return 0;
        const offset = address - win_base;
        if (offset == off_docr) return self.docr;
        if (offset == off_dosr) return if (self.flag) dopcf else 0;
        if (offset >= off_dodsr0 and offset < off_dodsr0 + 4) {
            const shift: u5 = @intCast((offset - off_dodsr0) * 8);
            return trim(self.dodsr0 >> shift, width);
        }
        if (offset >= off_dodsr1 and offset < off_dodsr1 + 4) {
            const shift: u5 = @intCast((offset - off_dodsr1) * 8);
            return trim(self.dodsr1 >> shift, width);
        }
        // DODIR is write-only and DOSCR is a clear strobe: both read zero on
        // silicon, and zero beats the sparse file's alternating stand-in. A
        // driver polling here is reading a register with no value to give.
        return 0;
    }

    pub fn write(self: *Doc, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        if (address < win_base or address - win_base >= win_span) return;
        const offset = address - win_base;
        if (offset == off_docr) {
            self.docr = @truncate(value);
            return;
        }
        if (offset == off_doscr) {
            if (@as(u8, @truncate(value)) & dopcf != 0) self.flag = false;
            return;
        }
        if (offset >= off_dodir and offset < off_dodir + 4) {
            self.store(offset - off_dodir, width, value);
            return;
        }
        if (offset >= off_dodsr0 and offset < off_dodsr0 + 4) {
            self.dodsr0 = merge(self.dodsr0, offset - off_dodsr0, width, value);
            return;
        }
        if (offset >= off_dodsr1 and offset < off_dodsr1 + 4) {
            self.dodsr1 = merge(self.dodsr1, offset - off_dodsr1, width, value);
            return;
        }
        // DOSR.DOPCF is read-only: it is cleared through DOSCR, never by
        // writing the status register.
    }

    pub fn block(self: *Doc) periph.Block {
        return .{
            .name = "DOC",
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

/// Fold a narrow write into a 32-bit register without disturbing the bytes the
/// access does not name.
fn merge(current: u32, byte_offset: u32, width: u3, value: u32) u32 {
    if (width >= 4 and byte_offset == 0) return value;
    const shift: u5 = @intCast(byte_offset * 8);
    const window = trim(0xFFFF_FFFF, width) << shift;
    return (current & ~window) | ((value << shift) & window);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Doc = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Doc = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one DOC register, so a test or a later slice does not have
/// to do the arithmetic itself.
pub fn regAddress(offset: u32) u32 {
    return win_base + offset;
}

pub const reg_docr = off_docr;
pub const reg_dosr = off_dosr;
pub const reg_doscr = off_doscr;
pub const reg_dodir = off_dodir;
pub const reg_dodsr0 = off_dodsr0;
pub const reg_dodsr1 = off_dodsr1;

const chip_self = @This();

const test_periph = chip_root.periph.registry;

const mod = @This();

const test_Doc = mod.Doc;

const test_Mode = mod.Mode;

const dcsel_shift = chip_self.compare.field.shift;

const test_dobw_32 = mod.dobw_32;

const test_dopcf = mod.dopcf;

const test_off_docr = mod.off_docr;

const test_off_dodir = mod.off_dodir;

const test_off_dodsr0 = mod.off_dodsr0;

const test_off_dodsr1 = mod.off_dodsr1;

const test_off_doscr = mod.off_doscr;

const test_off_dosr = mod.off_dosr;

const test_regAddress = mod.regAddress;

const docr_add_32: u32 = @backingInt(test_Mode.add) | test_dobw_32;

const docr_sub_32: u32 = @backingInt(test_Mode.subtract) | test_dobw_32;

test "an eight-entry add chain leaves the hardware sum in DODSR0" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 0);

    var expected: u32 = 0;
    const entries = [_]u32{ 1, 2, 3, 5, 8, 13, 21, 34 };
    for (entries) |entry| {
        unit.write(test_regAddress(test_off_dodir), 4, entry);
        expected += entry;
    }
    try std.testing.expectEqual(expected, unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dosr), 1));
    try std.testing.expectEqual(@as(u32, 8), unit.ops);
}

test "a seeded reference is the first operand, not a cleared accumulator" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 1000);
    unit.write(test_regAddress(test_off_dodir), 4, 24);
    try std.testing.expectEqual(@as(u32, 1024), unit.read(test_regAddress(test_off_dodsr0), 4));
}

test "a 16-bit add wraps at the width and latches DOPCF" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, @backingInt(test_Mode.add)); // DOBW clear
    unit.write(test_regAddress(test_off_dodsr0), 4, 0xFFF0);
    unit.write(test_regAddress(test_off_dodir), 4, 0x0020);
    try std.testing.expectEqual(@as(u32, 0x0010), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(u32, test_dopcf), unit.read(test_regAddress(test_off_dosr), 1));
}

test "a 32-bit add carries out of bit 31, which the C tree could not see" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 0xFFFF_FFF0);
    unit.write(test_regAddress(test_off_dodir), 4, 0x20);
    try std.testing.expectEqual(@as(u32, 0x10), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expect(unit.flag);
}

test "DOPCF is sticky until DOSCR clears it" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, @backingInt(test_Mode.add));
    unit.write(test_regAddress(test_off_dodsr0), 4, 0xFFFF);
    unit.write(test_regAddress(test_off_dodir), 4, 1); // carries
    try std.testing.expect(unit.flag);

    unit.write(test_regAddress(test_off_dodir), 4, 1); // does not carry
    try std.testing.expect(unit.flag); // still latched

    unit.write(test_regAddress(test_off_dosr), 1, 0); // read-only, no effect
    try std.testing.expect(unit.flag);

    unit.write(test_regAddress(test_off_doscr), 1, test_dopcf);
    try std.testing.expect(!unit.flag);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dosr), 1));
}

test "subtract borrows below zero and masks to the width" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_sub_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 100);
    unit.write(test_regAddress(test_off_dodir), 4, 40);
    try std.testing.expectEqual(@as(u32, 60), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expect(!unit.flag);

    unit.write(test_regAddress(test_off_dodir), 4, 100); // 60 - 100 borrows
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFD8), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expect(unit.flag);
}

test "compare leaves the accumulator alone and only moves the flag" {
    var match = test_Doc.init();
    match.write(test_regAddress(test_off_docr), 1, @backingInt(test_Mode.compare) | (1 << dcsel_shift) | test_dobw_32);
    match.write(test_regAddress(test_off_dodsr0), 4, 0xABCD_1234);
    match.write(test_regAddress(test_off_dodir), 4, 0xABCD_1234);
    try std.testing.expect(match.flag);
    try std.testing.expectEqual(@as(u32, 0xABCD_1234), match.read(test_regAddress(test_off_dodsr0), 4));

    var differ = test_Doc.init();
    differ.write(test_regAddress(test_off_docr), 1, @backingInt(test_Mode.compare) | test_dobw_32);
    differ.write(test_regAddress(test_off_dodsr0), 4, 7);
    differ.write(test_regAddress(test_off_dodir), 4, 7);
    try std.testing.expect(!differ.flag); // mismatch relation, operands match
    differ.write(test_regAddress(test_off_dodir), 4, 8);
    try std.testing.expect(differ.flag);
}

test "the reference and threshold take narrow writes and read back through aliases" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_dodsr0), 4, 0xAABB_CCDD);
    try std.testing.expectEqual(@as(u32, 0xDD), unit.read(test_regAddress(test_off_dodsr0), 1));
    try std.testing.expectEqual(@as(u32, 0xAABB), unit.read(test_regAddress(test_off_dodsr0 + 2), 2));
    unit.write(test_regAddress(test_off_dodsr0 + 2), 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0x1234_CCDD), unit.read(test_regAddress(test_off_dodsr0), 4));

    unit.write(test_regAddress(test_off_dodsr1), 4, 0x0000_FFFF);
    try std.testing.expectEqual(@as(u32, 0xFFFF), unit.read(test_regAddress(test_off_dodsr1), 4));
    try std.testing.expect(unit.quiet());
}

test "DODIR and DOSCR read zero rather than a stand-in value" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodir), 4, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dodir), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_doscr), 1));
    try std.testing.expectEqual(@as(u32, docr_add_32), unit.read(test_regAddress(test_off_docr), 1));
    try std.testing.expectEqual(test_Mode.add, unit.mode());
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), unit.widthMask());
}

test "the unit answers on the bus, in both windows" {
    var bus = test_periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = test_Doc.init();
    try bus.add(unit.block());

    bus.write(test_regAddress(test_off_docr), 1, docr_add_32);
    bus.write(test_regAddress(test_off_dodsr0), 4, 0);
    bus.write(test_periph.ns_base + (test_regAddress(test_off_dodir) - test_periph.base), 4, 0x2000);
    bus.write(test_regAddress(test_off_dodir), 4, 0x0024);
    try std.testing.expectEqual(@as(u32, 0x2024), bus.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
}

test "a byte store at DODIR is not an operand, it is a refusal" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 0x1000);
    unit.write(test_regAddress(test_off_dodir), 1, 0x24);
    // Nothing ran: the accumulator is untouched and the store is counted.
    try std.testing.expectEqual(@as(u32, 0x1000), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.ops);
    try std.testing.expectEqual(@as(u32, 1), unit.refused());
}

test "a halfword store above lane 0 is counted instead of vanishing" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 0x1000);
    unit.write(test_regAddress(test_off_dodir) + 2, 2, 0xBEEF);
    try std.testing.expectEqual(@as(u32, 0x1000), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.ops);
    try std.testing.expectEqual(@as(u32, 1), unit.refused());
}

test "a 32-bit operand put in as two halfwords runs nothing at all" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 0);
    unit.write(test_regAddress(test_off_dodir), 2, 0xDEAD);
    unit.write(test_regAddress(test_off_dodir) + 2, 2, 0xBEEF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.ops);
    try std.testing.expectEqual(@as(u32, 2), unit.refused());
}

test "a halfword store still carries the 16-bit operand ra8_hal/doc.zig writes" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, @backingInt(test_Mode.add)); // DOBW clear
    unit.write(test_regAddress(test_off_dodsr0), 4, 0x0100);
    unit.write(test_regAddress(test_off_dodir), 2, 0x0024);
    try std.testing.expectEqual(@as(u32, 0x0124), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.ops);
    try std.testing.expectEqual(@as(u32, 0), unit.refused());
}

test "a refused store keeps a unit out of quiet, so the run reports it" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    try std.testing.expect(unit.quiet());
    unit.write(test_regAddress(test_off_dodir) + 1, 1, 0x24);
    try std.testing.expect(!unit.quiet());
    try std.testing.expectEqual(@as(u32, 1), unit.refused());
}

test "a word store carries either width, which is the deinit zeroing" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 7);
    unit.write(test_regAddress(test_off_dodir), 4, 0);
    try std.testing.expectEqual(@as(u32, 7), unit.read(test_regAddress(test_off_dodsr0), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.ops);
    try std.testing.expectEqual(@as(u32, 0), unit.refused());
}

test "doc ignores zero-width and out-of-window accesses" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 0x1234_5678);
    unit.write(test_regAddress(test_off_dodsr0), 0, 0xDEAD_BEEF);
    unit.write(test_regAddress(test_off_dodir), 0, 99);
    unit.write(mod.win_base - 4, 4, 0xFFFF_FFFF);
    unit.write(mod.win_base + mod.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.dodsr0);
    try std.testing.expectEqual(@as(u32, 0), unit.ops);
    try std.testing.expectEqual(@as(u32, 0), unit.refused());
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_regAddress(test_off_dodsr0), 0));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mod.win_base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(mod.win_base + mod.win_span, 4));
}

test "doc saturates counters and wires pure peekFn" {
    var unit = test_Doc.init();
    unit.write(test_regAddress(test_off_docr), 1, docr_add_32);
    unit.write(test_regAddress(test_off_dodsr0), 4, 10);
    unit.ops = std.math.maxInt(u32);
    unit.narrow_writes = std.math.maxInt(u32);
    unit.write(test_regAddress(test_off_dodir), 4, 5);
    unit.write(test_regAddress(test_off_dodir), 1, 1);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.ops);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.narrow_writes);
    try std.testing.expect(!unit.quiet());

    const blk = unit.block();
    const peek = blk.peekFn orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 15), peek(blk.context, test_regAddress(test_off_dodsr0), 4));
}

test {
    _ = doc_compare;
    _ = dodir;
}
