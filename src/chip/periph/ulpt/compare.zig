//! ULPT compare match: the two values ULPTCMA and ULPTCMB, and whether the
//! down-counter has passed one.
//!
//! Until now ULPTCMA and ULPTCMB were storage. The unit took the write, gave
//! the value back on a read, counted the access, and the end-of-run report
//! said so in capitals: a compare was stored and never compared, so no flag
//! ever rose and an image waiting on one waited out its whole budget. dev's
//! board_periph_ulpt.c has the same hole from the same direction.
//!
//! ULPTCR shares AGTCR's layout (HUM Ch 25.2.1 p 1190, mirroring Ch 24.2.6
//! p 1175), which is what the ULPT file header has said since it was ported,
//! so the flags are AGTCR's flags at AGTCR's positions: TCMAF bit 6, TCMBF
//! bit 7, above TUNDF at bit 5. The AGT model in this tree raises those two
//! already; this is the same rule for the low-power channel.
//!
//! MODEL'S OWN RULE, not a register, carried over from the AGT file for the
//! same reason: a compare value of zero is unarmed. The real enable bits live
//! in a register no header in either tree gives an offset for, and without
//! them an armed-at-zero compare would match on every wrap.
//!
//! NOT MODELLED, AND NOT GUESSED: the compare-match interrupts. ULPT0's
//! combined ULPTI event is the one number this tree carries for the block, so
//! a match sets its flag and is counted, and the event path still only sees
//! the underflow.
//!
//! A NOTE ON THE UNDERFLOW BIT, because the two trees disagree and this file
//! does not settle it. ra8-firmware's ra8_ulpt_regs.h numbers ULPTCR as TUNF
//! bit 4, TEDGA bit 5, TEDGB bit 6. dev's board_periph_ulpt.c, this model and
//! the ulpt image all use bit 5 for the underflow. The firmware driver never
//! reads any of the three, so nothing on that side depends on it. TUNDF is
//! left where the two emulator trees and the image already agree, and the
//! compare flags sit above it in AGTCR's order rather than moving it on a
//! header this tree cannot check against the manual.

const std = @import("std");

/// ULPTCR status flags, in AGTCR's order.
pub const flag = struct {
    pub const undf: u8 = 0x20;
    pub const cmaf: u8 = 0x40;
    pub const cmbf: u8 = 0x80;
    /// The bits a control write can keep rather than set.
    pub const all: u8 = undf | cmaf | cmbf;
};

/// Which of the two compares a crossing belongs to.
pub const Which = enum { a, b };

/// The pair of compare values for one channel, and what they have matched.
pub const Pair = struct {
    a: u32 = 0,
    b: u32 = 0,
    matches_a: u32 = 0,
    matches_b: u32 = 0,
    /// Reads and writes of either register, so an image that only programs a
    /// compare and never reaches one still shows up in the report.
    touches: u32 = 0,

    pub fn quiet(self: *const Pair) bool {
        return self.touches == 0 and self.matches_a == 0 and self.matches_b == 0;
    }

    /// A compare value of zero is unarmed (see the model rule in the header).
    pub fn armed(self: *const Pair, which: Which) bool {
        return self.value(which) != 0;
    }

    pub fn value(self: *const Pair, which: Which) u32 {
        return switch (which) {
            .a => self.a,
            .b => self.b,
        };
    }

    pub fn matches(self: *const Pair, which: Which) u32 {
        return switch (which) {
            .a => self.matches_a,
            .b => self.matches_b,
        };
    }

    /// Record a read or write of one of the two registers.
    pub fn touch(self: *Pair) void {
        self.touches +%= 1;
    }

    pub fn set(self: *Pair, which: Which, new_value: u32) void {
        switch (which) {
            .a => self.a = new_value,
            .b => self.b = new_value,
        }
        self.touch();
    }

    /// The flags a chunk of counting from `before` to `after` raises. Counting
    /// down, so `wrapped` says the chunk went through the reload.
    pub fn step(self: *Pair, before: u32, after: u32, wrapped: bool, reload: u32) u8 {
        var raised: u8 = 0;
        if (self.armed(.a) and crossed(before, after, wrapped, reload, self.a)) {
            self.matches_a +%= 1;
            raised |= flag.cmaf;
        }
        if (self.armed(.b) and crossed(before, after, wrapped, reload, self.b)) {
            self.matches_b +%= 1;
            raised |= flag.cmbf;
        }
        return raised;
    }
};

/// Did a down-count from `before` to `after` pass `target`?
///
/// Without a wrap the chunk covers (after, before], so the target has to sit
/// below where the count started and at or above where it ended. With a wrap
/// the chunk is that same span plus everything from the reload down to the
/// new count, which is the half the AGT model gets right and dev does not
/// model at all.
pub fn crossed(before: u32, after: u32, wrapped: bool, reload: u32, target: u32) bool {
    if (!wrapped) return target < before and target >= after;
    return target < before or (target >= after and target <= reload);
}

const compare = @This();

test "an untouched pair is quiet" {
    const pair = compare.Pair{};
    try std.testing.expect(pair.quiet());
}

test "storing a compare value is a touch" {
    var pair = compare.Pair{};
    pair.set(.a, 0x1234);
    try std.testing.expectEqual(@as(u32, 0x1234), pair.a);
    try std.testing.expectEqual(@as(u32, 1), pair.touches);
    try std.testing.expect(!pair.quiet());
}

test "a read-side touch is counted without changing a value" {
    var pair = compare.Pair{};
    pair.set(.b, 0x40);
    pair.touch();
    try std.testing.expectEqual(@as(u32, 2), pair.touches);
    try std.testing.expectEqual(@as(u32, 0x40), pair.b);
}

test "a compare of zero is unarmed" {
    var pair = compare.Pair{};
    try std.testing.expect(!pair.armed(.a));
    try std.testing.expect(!pair.armed(.b));
    // A count sweeping the whole range must not match it.
    try std.testing.expectEqual(@as(u8, 0), pair.step(0x100, 0x00, false, 0x100));
}

test "a plain down-count past A raises TCMAF once" {
    var pair = compare.Pair{};
    pair.set(.a, 0x80);
    const raised = pair.step(0x100, 0x40, false, 0x100);
    try std.testing.expectEqual(compare.flag.cmaf, raised);
    try std.testing.expectEqual(@as(u32, 1), pair.matches_a);
    try std.testing.expectEqual(@as(u32, 0), pair.matches_b);
}

test "a count that stops short of A raises nothing" {
    var pair = compare.Pair{};
    pair.set(.a, 0x40);
    try std.testing.expectEqual(@as(u8, 0), pair.step(0x100, 0x80, false, 0x100));
    try std.testing.expectEqual(@as(u32, 0), pair.matches_a);
}

test "landing exactly on A counts as passing it" {
    var pair = compare.Pair{};
    pair.set(.a, 0x80);
    try std.testing.expectEqual(compare.flag.cmaf, pair.step(0x100, 0x80, false, 0x100));
}

test "starting exactly on A does not re-match it" {
    var pair = compare.Pair{};
    pair.set(.a, 0x80);
    try std.testing.expectEqual(@as(u8, 0), pair.step(0x80, 0x40, false, 0x100));
}

test "both compares in one chunk raise both flags" {
    var pair = compare.Pair{};
    pair.set(.a, 0xC0);
    pair.set(.b, 0x60);
    const raised = pair.step(0x100, 0x20, false, 0x100);
    try std.testing.expectEqual(compare.flag.cmaf | compare.flag.cmbf, raised);
    try std.testing.expectEqual(@as(u32, 1), pair.matches_a);
    try std.testing.expectEqual(@as(u32, 1), pair.matches_b);
}

test "a wrapping chunk matches a compare below where it started" {
    var pair = compare.Pair{};
    pair.set(.a, 0x10);
    // 0x20 down through zero, reloading to 0x100 and landing on 0xF0.
    try std.testing.expectEqual(compare.flag.cmaf, pair.step(0x20, 0xF0, true, 0x100));
}

test "a wrapping chunk matches a compare it reached after the reload" {
    var pair = compare.Pair{};
    pair.set(.b, 0xF8);
    try std.testing.expectEqual(compare.flag.cmbf, pair.step(0x20, 0xF0, true, 0x100));
}

test "a wrapping chunk skips a compare in neither half" {
    var pair = compare.Pair{};
    pair.set(.a, 0x80);
    try std.testing.expectEqual(@as(u8, 0), pair.step(0x20, 0xF0, true, 0x100));
    try std.testing.expectEqual(@as(u32, 0), pair.matches_a);
}

test "repeated crossings accumulate per compare" {
    var pair = compare.Pair{};
    pair.set(.a, 0x80);
    // Down past it once, then round the reload and down past it again.
    _ = pair.step(0x100, 0x40, false, 0x100);
    _ = pair.step(0x40, 0xF0, true, 0x100);
    _ = pair.step(0xF0, 0x20, false, 0x100);
    try std.testing.expectEqual(@as(u32, 2), pair.matches_a);
}

test "a wrap that reloads above the compare does not match it" {
    var pair = compare.Pair{};
    pair.set(.a, 0x80);
    // 0x40 down through zero, landing on 0xC0: the chunk covered [0, 0x40)
    // and [0xC0, 0x100], and 0x80 is in neither.
    try std.testing.expectEqual(@as(u8, 0), pair.step(0x40, 0xC0, true, 0x100));
    try std.testing.expectEqual(@as(u32, 0), pair.matches_a);
}

test "value and matches answer per side" {
    var pair = compare.Pair{};
    pair.set(.a, 0x11);
    pair.set(.b, 0x22);
    _ = pair.step(0x100, 0x00, false, 0x100);
    try std.testing.expectEqual(@as(u32, 0x11), pair.value(.a));
    try std.testing.expectEqual(@as(u32, 0x22), pair.value(.b));
    try std.testing.expectEqual(@as(u32, 1), pair.matches(.a));
    try std.testing.expectEqual(@as(u32, 1), pair.matches(.b));
}

test "the flag masks sit above TUNDF in AGTCR order" {
    try std.testing.expectEqual(@as(u8, 0x20), compare.flag.undf);
    try std.testing.expectEqual(@as(u8, 0x40), compare.flag.cmaf);
    try std.testing.expectEqual(@as(u8, 0x80), compare.flag.cmbf);
    try std.testing.expectEqual(@as(u8, 0xE0), compare.flag.all);
}

test "crossed is the whole rule, both halves of a wrap" {
    try std.testing.expect(compare.crossed(0x100, 0x40, false, 0x100, 0x80));
    try std.testing.expect(!compare.crossed(0x100, 0x40, false, 0x100, 0x20));
    try std.testing.expect(compare.crossed(0x20, 0xF0, true, 0x100, 0x10));
    try std.testing.expect(compare.crossed(0x20, 0xF0, true, 0x100, 0xFF));
    try std.testing.expect(!compare.crossed(0x20, 0xF0, true, 0x100, 0x80));
}
