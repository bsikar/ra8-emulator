//! Which FUNCTION a run spent itself in.
//!
//! src/session/hotspots.zig samples raw program counters, and on a run that
//! is doing anything at all that is too fine to answer "who burned this
//! run". Measured on `threadx_blink` at two seconds: the pc table reports
//! 47% in one spin and then "17426 other address(es) did not stay in the
//! table", so nearly half the run is accounted for by a remainder with no
//! name on it. Sixteen slots cannot hold a working thread's addresses.
//!
//! A function is the granularity the question is actually asked at, and
//! there are a few hundred of them against tens of thousands of
//! addresses, so the same sixteen slots stop churning and the remainder
//! shrinks to something a reader can trust.
//!
//! The counting policy is NOT duplicated here. A site is still an address
//! and a count, still evicts the weakest slot when full, still reports a
//! share of the whole run: this keys hotspots.Table by the function's
//! start address instead of by the pc, and that is the entire difference.
//!
//! The symbol scan runs once per chunk boundary rather than once per
//! instruction, which is the same place the pc sample already happens.
//! Deliberately uncached: the image carries a few hundred functions and a
//! boundary already costs tens of thousands of instructions, so a cache
//! would buy nothing worth the state it would have to keep correct.
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const hotspots = @import("hotspots.zig");
pub const profile = @import("profile.zig");
const symbols = @import("symbols.zig");
const test_ra8_board = @import("ra8_board");

/// The sampled functions of one run.
pub const Table = struct {
    image: elf.Image,
    /// The counting policy, keyed by function start address.
    sites: hotspots.Table = .{},
    /// Boundaries that landed outside every sized function symbol. Kept
    /// so a run that spends itself in code the image cannot name says so
    /// rather than quietly reporting a smaller total.
    unnamed: u64 = 0,

    /// Record one boundary's program counter against the function holding
    /// it. A pc with no function keeps its own address, so the line still
    /// appears and the totals still add up.
    pub fn sample(self: *Table, pc: u32) void {
        if (symbols.inside(self.image, pc)) |found| {
            self.sites.sample(pc -% found.offset);
            return;
        }
        self.unnamed += 1;
        self.sites.sample(pc);
    }
};

const test_self = @This();

const test_functions = test_self;
const test_elf = test_ra8_board.image.elf;

/// An ELF header with no sections on it, so `symbols.inside` finds no
/// symbol table, every pc comes back unnamed, and the path this file owns
/// is the one under test. Zeroed rather than empty: the header is read
/// before the section count is, so the bytes have to be there.
const headless: [64]u8 = @splat(0);

fn bare() test_elf.Image {
    return .{ .bytes = &headless };
}

test "a pc with no function keeps its own address and is counted as unnamed" {
    var table = test_functions.Table{ .image = bare() };
    table.sample(0x0200_1234);
    try std.testing.expectEqual(@as(u64, 1), table.unnamed);
    try std.testing.expectEqual(@as(u64, 1), table.sites.total);
}

test "the same unnamed address folds into one site" {
    var table = test_functions.Table{ .image = bare() };
    for (0..40) |_| {
        table.sample(0x0200_1234);
    }
    try std.testing.expectEqual(@as(u64, 40), table.sites.total);
    try std.testing.expectEqual(@as(usize, 1), table.sites.used);
    try std.testing.expectEqual(@as(u64, 40), table.unnamed);
}

test "the run's total counts every sample, named or not" {
    var table = test_functions.Table{ .image = bare() };
    for (0..7) |index| {
        table.sample(@intCast(0x0200_0000 + index * 4));
    }
    try std.testing.expectEqual(@as(u64, 7), table.sites.total);
    try std.testing.expectEqual(@as(usize, 7), table.sites.used);
}

test "a table nothing was sampled into stays quiet" {
    var table = test_functions.Table{ .image = bare() };
    try std.testing.expect(table.sites.quiet());
    try std.testing.expectEqual(@as(u64, 0), table.unnamed);
}
