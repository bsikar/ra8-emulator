//! What a report reads out of the GLCDC after a run (RA8EMU-631).
//!
//! A read through the bus counts a dark read when the graphics power domain
//! is off, and a report looking at a register afterwards must not: the
//! run's own count would change because somebody looked. Everything else a
//! GLCDC read does is already free of side effects, so a peek is the same
//! word cut to the same lanes. A dark block peeks zero, as it reads.
const std = @import("std");

const glcdc = @import("glcdc.zig");
const lanes = @import("../lanes.zig");

const chip_root = @import("../../root.zig");

/// The registry's peek for the GLCDC block.
pub fn thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *glcdc.Glcdc = @ptrCast(@alignCast(context));
    if (!self.domain.powered()) return 0;
    const offset = address -% glcdc.win_base;
    if (offset >= glcdc.win_span) return 0;
    return lanes.part(self.readWord(lanes.word(offset)), lanes.lane(offset), width);
}

const test_glcdc = chip_root.periph.glcdc;

const pdctr = chip_root.periph.pdctr;

const prcr = chip_root.periph.prcr;

const bg_bgc = test_glcdc.win_base + test_glcdc.off.bg_bgc;

test "a powered block peeks the backdrop colour a read would return" {
    var guard = prcr.Prcr.init();
    guard.write(prcr.win_base, 2, prcr.unlockWord(pdctr.guard));
    var domain = pdctr.Pdctr.init(&guard, .graphics);
    domain.write(pdctr.Domain.graphics.base(), 1, 0);
    var unit = test_glcdc.Glcdc.init(&domain);
    unit.write(bg_bgc, 4, 0x0000_00FF);
    const peek = unit.block().peekFn.?;
    try std.testing.expectEqual(unit.read(bg_bgc, 4), peek(&unit, bg_bgc, 4));
    try std.testing.expectEqual(@as(u32, 0xFF), peek(&unit, bg_bgc, 4));
    try std.testing.expectEqual(@as(u32, 0xFF), peek(&unit, bg_bgc, 1));
}

test "a dark block peeks zero and counts no dark read" {
    const guard = prcr.Prcr.init();
    const domain = pdctr.Pdctr.init(&guard, .graphics);
    var unit = test_glcdc.Glcdc.init(&domain);
    const before = unit.dark_reads;
    try std.testing.expectEqual(@as(u32, 0), unit.block().peekFn.?(&unit, bg_bgc, 4));
    try std.testing.expectEqual(before, unit.dark_reads);
}
