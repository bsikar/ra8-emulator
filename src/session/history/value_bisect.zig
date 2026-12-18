//! Value bisection: deciding, from the checkpoint engine's record of which
//! pages were written, that a watched range cannot have changed inside an
//! interval.
//!
//! The rule is "not written at all", never "same contents at both ends":
//! equal page hashes cannot rule out a change and change-back (A to B to A)
//! inside the interval, and that is a real change a reverse search must
//! stop at. An interval is skippable only when a record exists and every
//! watched page is absent from it. No record, or no pages to check, means
//! the interval is replayed.
//!
//! This only speeds up a search for the latest write that changed a value;
//! a plain watch never consults it.
const std = @import("std");

const dirty_pages = @import("dirty_pages.zig");
const touched_pages = @import("touched_pages.zig");

pub const PageKey = touched_pages.PageKey;
pub const Touched = touched_pages.Touched;

/// Whether no watched page was written across the interval from
/// checkpoint `since` that `touched` describes. Null (no record), or a
/// record that starts at a different checkpoint (one between was thinned
/// away, so the record covers less than the interval), is never skippable.
pub fn untouched(touched: ?*const Touched, since: u32, pages: []const PageKey) bool {
    const record = touched orelse return false;
    if (record.since != since) return false;
    if (pages.len == 0) return false;
    for (pages) |key| if (record.isTouched(key)) return false;
    return true;
}

const test_self = @This();

const bisect = test_self;
const DirtyPages = dirty_pages.DirtyPages;

const key_a: bisect.PageKey = .{ .space = .cpu0_sram, .page_index = 0 };
const key_b: bisect.PageKey = .{ .space = .cpu0_sram, .page_index = 9 };

fn test_record(dirty: *DirtyPages, since: u32) !bisect.Touched {
    return bisect.Touched.fromDirty(std.testing.allocator, since, dirty);
}

test "an interval with no watched page written is skippable" {
    var dirty = try DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();
    dirty.markDirty(.cpu0_sram, 4);
    var touched = try test_record(&dirty, 2);
    defer touched.deinit();
    try std.testing.expect(bisect.untouched(&touched, 2, &.{ key_a, key_b }));
}

test "any watched page written makes the interval replay" {
    var dirty = try DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();
    dirty.markDirty(.cpu0_sram, 9);
    var touched = try test_record(&dirty, 2);
    defer touched.deinit();
    try std.testing.expect(!bisect.untouched(&touched, 2, &.{ key_a, key_b }));
}

test "a missing record, an empty page list or a record from another checkpoint never skips" {
    var dirty = try DirtyPages.init(std.testing.allocator);
    defer dirty.deinit();
    var touched = try test_record(&dirty, 2);
    defer touched.deinit();
    try std.testing.expect(!bisect.untouched(null, 2, &.{key_a}));
    try std.testing.expect(!bisect.untouched(&touched, 2, &.{}));
    // The record starts at checkpoint 2 but the interval starts at 1: a
    // checkpoint between was thinned, so the record covers only part of it.
    try std.testing.expect(!bisect.untouched(&touched, 1, &.{key_a}));
}
