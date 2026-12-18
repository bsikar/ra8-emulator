//! The DOC comparator's detection condition: which relation DOCR.DCSEL asks for.
//!
//! In compare mode (DOCR.OMS == 00) a DODIR write moves no accumulator; it only
//! asks a question, and DCSEL[2:0] (DOCR bits 6:4) picks which one. Four of the
//! six relations weigh DODIR against DODSR0 alone; the two window relations put
//! DODIR between DODSR0 (the lower bound) and DODSR1 (the upper), which is the
//! only thing in this part that reads DODSR1 at all. Until now DODSR1 was a
//! register that took writes and answered them and nothing else, and every
//! encoding but "match" collapsed into "mismatch", so a window comparison
//! latched DOPCF on every value outside `DODIR == DODSR0`, window or not.
//!
//! The live consumers are ra8_doc_set_window() and ra8_doc_window_compare() in
//! libs/ra8_hal/src/ra8_doc.c on zig/dev: set_window writes DOCR with DCSEL 4
//! or 5, DODSR0 = lower, DODSR1 = upper, and window_compare then writes DODIR
//! and reads DOPCF back out of DOSR.
//!
//! Encodings, from ra8_docr_dcsel_t in ra8_doc_regs.h (HUM Ch 57.2.1 p 3519):
//!
//!   0 mismatch  DODSR0 != DODIR
//!   1 match     DODSR0 == DODIR
//!   2 lower     DODSR0 >  DODIR
//!   3 upper     DODSR0 <  DODIR
//!   4 inside    DODSR0 <  DODIR <  DODSR1
//!   5 outside   DODIR  <  DODSR0 or DODSR1 < DODIR
//!
//! Every comparison is strict: a DODIR equal to either bound satisfies neither
//! window relation, which the header states outright ("Boundary values do NOT
//! satisfy either window condition").
//!
//! NOT MODELLED, AND NOT GUESSED: encodings 6 and 7. Both trees call them
//! reserved and the HAL asserts they are never written, so they are treated as
//! the reset relation (mismatch) and named as reserved rather than given an
//! invented shape.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// DOCR.DCSEL[2:0] field geometry (HUM Ch 57.2.1 p 3519).
pub const field = struct {
    pub const mask: u8 = 0x70;
    pub const shift: u3 = 4;
};

/// The detection condition a comparison answers.
pub const Relation = enum(u3) {
    mismatch = 0,
    match = 1,
    lower = 2,
    upper = 3,
    inside = 4,
    outside = 5,
    _,

    /// The relation DOCR currently selects.
    pub fn of(docr: u8) Relation {
        return @fromBackingInt(@intCast(@as(u3, @truncate((docr & field.mask) >> field.shift))));
    }

    /// Whether this relation reads DODSR1 as an upper bound.
    pub fn windowed(self: Relation) bool {
        return self == .inside or self == .outside;
    }

    pub fn name(self: Relation) []const u8 {
        return switch (self) {
            .mismatch => "DODSR0 != DODIR",
            .match => "DODSR0 == DODIR",
            .lower => "DODSR0 > DODIR",
            .upper => "DODSR0 < DODIR",
            .inside => "inside window",
            .outside => "outside window",
            _ => "reserved condition",
        };
    }
};

/// Does the relation hold for this operand? `input`, `reference` and `upper`
/// are DODIR, DODSR0 and DODSR1, each already masked to the DOBW width.
pub fn hit(relation: Relation, input: u32, reference: u32, upper: u32) bool {
    return switch (relation) {
        .match => input == reference,
        .lower => reference > input,
        .upper => reference < input,
        .inside => reference < input and input < upper,
        .outside => input < reference or upper < input,
        // Encoding 0, and the two reserved encodings with it: the reset
        // relation, which is the one dev modelled for every non-match code.
        else => input != reference,
    };
}

const compare = chip_root.periph.doc.compare;

const doc = chip_root.periph.doc;

fn test_docr(dcsel: u8) u8 {
    return dcsel << compare.field.shift;
}

test "DCSEL is read out of DOCR bits 6:4, ignoring the mode and width bits" {
    // OMS=00, DOBW clear, DCSEL=4.
    try std.testing.expectEqual(compare.Relation.inside, compare.Relation.of(0x40));
    // The same relation with DOBW set alongside it.
    try std.testing.expectEqual(compare.Relation.inside, compare.Relation.of(0x48));
    try std.testing.expectEqual(compare.Relation.outside, compare.Relation.of(0x50));
    try std.testing.expectEqual(compare.Relation.mismatch, compare.Relation.of(0x00));
}

test "the four single-reference relations weigh DODIR against DODSR0" {
    try std.testing.expect(compare.hit(.mismatch, 7, 9, 0));
    try std.testing.expect(!compare.hit(.mismatch, 9, 9, 0));
    try std.testing.expect(compare.hit(.match, 9, 9, 0));
    try std.testing.expect(!compare.hit(.match, 7, 9, 0));
    // lower: DODSR0 > DODIR.
    try std.testing.expect(compare.hit(.lower, 7, 9, 0));
    try std.testing.expect(!compare.hit(.lower, 11, 9, 0));
    // upper: DODSR0 < DODIR.
    try std.testing.expect(compare.hit(.upper, 11, 9, 0));
    try std.testing.expect(!compare.hit(.upper, 7, 9, 0));
}

test "inside window is strict at both bounds" {
    try std.testing.expect(compare.hit(.inside, 0x1000, 0x0800, 0x1800));
    try std.testing.expect(!compare.hit(.inside, 0x0400, 0x0800, 0x1800));
    try std.testing.expect(!compare.hit(.inside, 0x1C00, 0x0800, 0x1800));
    // Boundary values satisfy neither window condition.
    try std.testing.expect(!compare.hit(.inside, 0x0800, 0x0800, 0x1800));
    try std.testing.expect(!compare.hit(.inside, 0x1800, 0x0800, 0x1800));
}

test "outside window is the strict complement of inside, bounds included" {
    try std.testing.expect(compare.hit(.outside, 0x0400, 0x0800, 0x1800));
    try std.testing.expect(compare.hit(.outside, 0x1C00, 0x0800, 0x1800));
    try std.testing.expect(!compare.hit(.outside, 0x1000, 0x0800, 0x1800));
    // A bound is in neither window, so it is outside-false as well.
    try std.testing.expect(!compare.hit(.outside, 0x0800, 0x0800, 0x1800));
    try std.testing.expect(!compare.hit(.outside, 0x1800, 0x0800, 0x1800));
}

test "only the window relations read DODSR1" {
    try std.testing.expect(compare.Relation.inside.windowed());
    try std.testing.expect(compare.Relation.outside.windowed());
    try std.testing.expect(!compare.Relation.match.windowed());
    try std.testing.expect(!compare.Relation.upper.windowed());
    try std.testing.expect(!compare.Relation.mismatch.windowed());
}

test "the reserved encodings answer as the reset relation and say so" {
    const reserved: compare.Relation = @fromBackingInt(@intCast(6));
    try std.testing.expect(compare.hit(reserved, 7, 9, 0));
    try std.testing.expect(!compare.hit(reserved, 9, 9, 0));
    try std.testing.expect(!reserved.windowed());
    try std.testing.expectEqualStrings("reserved condition", reserved.name());
}

test "an inside-window compare latches DOPCF only for a value between the bounds" {
    var unit = doc.Doc.init();
    unit.write(doc.win_base + doc.off_docr, 1, test_docr(4));
    unit.write(doc.win_base + doc.off_dodsr0, 2, 0x0800);
    unit.write(doc.win_base + doc.off_dodsr1, 2, 0x1800);

    unit.write(doc.win_base + doc.off_dodir, 2, 0x0400);
    try std.testing.expectEqual(@as(u32, 0), unit.read(doc.win_base + doc.off_dosr, 1));

    unit.write(doc.win_base + doc.off_dodir, 2, 0x1000);
    try std.testing.expectEqual(@as(u32, doc.dopcf), unit.read(doc.win_base + doc.off_dosr, 1));

    // The accumulator is untouched by a comparison, window or not.
    try std.testing.expectEqual(@as(u32, 0x0800), unit.read(doc.win_base + doc.off_dodsr0, 4));
}

test "an outside-window compare answers the other way round on the same bounds" {
    var unit = doc.Doc.init();
    unit.write(doc.win_base + doc.off_docr, 1, test_docr(5));
    unit.write(doc.win_base + doc.off_dodsr0, 2, 0x0800);
    unit.write(doc.win_base + doc.off_dodsr1, 2, 0x1800);

    unit.write(doc.win_base + doc.off_dodir, 2, 0x1000);
    try std.testing.expectEqual(@as(u32, 0), unit.read(doc.win_base + doc.off_dosr, 1));

    unit.write(doc.win_base + doc.off_dodir, 2, 0x1C00);
    try std.testing.expectEqual(@as(u32, doc.dopcf), unit.read(doc.win_base + doc.off_dosr, 1));
}

test "a window compare no longer latches the way a bare mismatch would" {
    // The value is not equal to DODSR0, which is what used to set the flag for
    // every encoding but match, and it is inside the window, so outside must
    // stay clear.
    var unit = doc.Doc.init();
    unit.write(doc.win_base + doc.off_docr, 1, test_docr(5));
    unit.write(doc.win_base + doc.off_dodsr0, 2, 0x0800);
    unit.write(doc.win_base + doc.off_dodsr1, 2, 0x1800);
    unit.write(doc.win_base + doc.off_dodir, 2, 0x0C00);
    try std.testing.expectEqual(@as(u32, 0), unit.read(doc.win_base + doc.off_dosr, 1));
}

test "windowed compares are counted and the rest are not" {
    var unit = doc.Doc.init();
    unit.write(doc.win_base + doc.off_docr, 1, test_docr(1));
    unit.write(doc.win_base + doc.off_dodir, 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 0), unit.windows);

    unit.write(doc.win_base + doc.off_docr, 1, test_docr(4));
    unit.write(doc.win_base + doc.off_dodsr1, 2, 0x1800);
    unit.write(doc.win_base + doc.off_dodir, 2, 0x0001);
    unit.write(doc.win_base + doc.off_dodir, 2, 0x0002);
    try std.testing.expectEqual(@as(u32, 2), unit.windows);
    try std.testing.expectEqual(compare.Relation.inside, unit.relation());
}

test "a 16-bit window ignores anything DODSR1 carries above the width" {
    var unit = doc.Doc.init();
    unit.write(doc.win_base + doc.off_docr, 1, test_docr(4));
    unit.write(doc.win_base + doc.off_dodsr0, 4, 0x0000_0800);
    unit.write(doc.win_base + doc.off_dodsr1, 4, 0xDEAD_1800);
    unit.write(doc.win_base + doc.off_dodir, 2, 0x1000);
    try std.testing.expectEqual(@as(u32, doc.dopcf), unit.read(doc.win_base + doc.off_dosr, 1));
}
