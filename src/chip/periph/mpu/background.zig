//! The background region: every address the firmware left outside all of its
//! enabled MPU regions.
//!
//! An enabled MPU does not leave the rest of the address space alone. Inside
//! a region RBAR/RLAR say what is allowed; outside every one of them there is
//! no region to consult, so CTRL.PRIVDEFENA alone decides. Clear, and the
//! background is refused to privileged and unprivileged code alike. Set, and
//! privileged code gets the default memory map back while unprivileged code
//! is still refused, which is the whole point of the bit: a supervisor that
//! wants its own free run of memory without handing the same to its threads.
//!
//! WHY THE SPANS AND NOT JUST THE RULE. Enforcement traps address ranges, so
//! refusing the background needs the ranges it occupies, and those are the
//! complement of what the table covers. Regions may overlap and arrive in any
//! order, so the spans are sorted and merged before the complement is taken.
//! At most one gap opens below the lowest region, one above the highest, and
//! one between each neighbouring pair.

const std = @import("std");

const mpu = @import("mpu.zig");

const chip_root = @import("../../root.zig");

pub const limits = struct {
    /// The most gaps a full table can leave.
    pub const spans: usize = mpu.geometry.max_regions + 1;
    /// The highest address, and so the top of a gap that runs to the end.
    pub const top: u32 = 0xFFFF_FFFF;
};

/// One stretch of address space no enabled region covers, inclusive at both
/// ends the way a region's own base and limit are.
pub const Span = struct {
    base: u32,
    limit: u32,
};

/// Whether an access landing outside every enabled region is refused. A
/// disabled MPU refuses nothing at all, so the background only exists while
/// CTRL.ENABLE stands.
pub fn refuses(unit: *const mpu.Mpu, privileged: bool) bool {
    if (!unit.on()) return false;
    if (!privileged) return true;
    return !unit.privilegedDefault();
}

/// The spans no enabled region covers, lowest first, written into `out` and
/// returned as the slice of it that was filled.
pub fn gaps(unit: *const mpu.Mpu, out: *[limits.spans]Span) []Span {
    var covered: [mpu.geometry.max_regions]Span = undefined;
    const taken = collect(unit, &covered);
    sortByBase(taken);
    var found: usize = 0;
    // The lowest address not yet accounted for, kept a word wider than an
    // address so a region ending at the very top can step past it.
    var next: u64 = 0;
    for (taken) |span| {
        if (span.base > next) {
            out[found] = .{ .base = @intCast(next), .limit = span.base - 1 };
            found += 1;
        }
        const after: u64 = @as(u64, span.limit) + 1;
        if (after > next) next = after;
    }
    if (next <= limits.top) {
        out[found] = .{ .base = @intCast(next), .limit = limits.top };
        found += 1;
    }
    return out[0..found];
}

/// The span of every enabled region, in table order. An entry programmed with
/// no bytes covers nothing and is left out.
fn collect(unit: *const mpu.Mpu, out: *[mpu.geometry.max_regions]Span) []Span {
    var count: usize = 0;
    const active = @min(unit.region_count, @as(u8, mpu.geometry.max_regions));
    for (unit.table[0..active]) |region| {
        if (region.bytes() == 0) continue;
        out[count] = .{ .base = region.base, .limit = region.limit };
        count += 1;
    }
    return out[0..count];
}

/// Insertion sort: the table is eight entries long, so the simple one is the
/// right one.
fn sortByBase(spans: []Span) void {
    var i: usize = 1;
    while (i < spans.len) : (i += 1) {
        const held = spans[i];
        var j: usize = i;
        while (j > 0 and spans[j - 1].base > held.base) : (j -= 1) {
            spans[j] = spans[j - 1];
        }
        spans[j] = held;
    }
}

const test_mpu = chip_root.periph.mpu;

const background = @This();

/// A table with the given spans enabled, written the way the firmware would
/// through RBAR/RLAR so the region fields come out of the real decoder.
fn tableOf(spans: []const [2]u32) test_mpu.Mpu {
    var unit = test_mpu.Mpu{};
    for (spans, 0..) |span, i| {
        unit.table[i] = test_mpu.Region.fromPair(
            span[0] | test_mpu.field.rbar_ap_unprivileged,
            (span[1] & test_mpu.field.address) | test_mpu.field.rlar_enable,
        );
    }
    return unit;
}

fn gapsOf(unit: *const test_mpu.Mpu, out: *[background.limits.spans]background.Span) []background.Span {
    return background.gaps(unit, out);
}

test "an empty table leaves the whole address space in the background" {
    const unit = test_mpu.Mpu{};
    var out: [background.limits.spans]background.Span = undefined;
    const found = gapsOf(&unit, &out);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqual(@as(u32, 0), found[0].base);
    try std.testing.expectEqual(background.limits.top, found[0].limit);
}

test "one region in the middle leaves a gap either side" {
    const unit = tableOf(&.{.{ 0x2000_0000, 0x2000_FFFF }});
    var out: [background.limits.spans]background.Span = undefined;
    const found = gapsOf(&unit, &out);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqual(@as(u32, 0), found[0].base);
    try std.testing.expectEqual(@as(u32, 0x1FFF_FFFF), found[0].limit);
    try std.testing.expectEqual(@as(u32, 0x2001_0000), found[1].base);
    try std.testing.expectEqual(background.limits.top, found[1].limit);
}

test "regions out of order still give gaps lowest first" {
    const unit = tableOf(&.{
        .{ 0x2000_0000, 0x2000_FFFF },
        .{ 0x0000_0000, 0x0000_FFFF },
    });
    var out: [background.limits.spans]background.Span = undefined;
    const found = gapsOf(&unit, &out);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqual(@as(u32, 0x0001_0000), found[0].base);
    try std.testing.expectEqual(@as(u32, 0x1FFF_FFFF), found[0].limit);
    try std.testing.expectEqual(@as(u32, 0x2001_0000), found[1].base);
}

test "overlapping regions do not open a gap between them" {
    const unit = tableOf(&.{
        .{ 0x2000_0000, 0x2000_FFFF },
        .{ 0x2000_8000, 0x2001_FFFF },
    });
    var out: [background.limits.spans]background.Span = undefined;
    const found = gapsOf(&unit, &out);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqual(@as(u32, 0x1FFF_FFFF), found[0].limit);
    try std.testing.expectEqual(@as(u32, 0x2002_0000), found[1].base);
}

test "a region running to the top leaves no gap above it" {
    const unit = tableOf(&.{
        .{ 0x0000_0000, 0xDFFF_FFFF },
        .{ 0xE000_0000, 0xFFFF_FFE0 },
    });
    var out: [background.limits.spans]background.Span = undefined;
    const found = gapsOf(&unit, &out);
    // RLAR's low five bits are always set, so the second region really does
    // reach 0xFFFFFFFF and the complement is empty.
    try std.testing.expectEqual(@as(usize, 0), found.len);
}

test "a disabled entry covers nothing and does not close a gap" {
    var unit = tableOf(&.{.{ 0x2000_0000, 0x2000_FFFF }});
    unit.table[1] = test_mpu.Region.fromPair(0x3000_0000, 0x3000_FFE0);
    var out: [background.limits.spans]background.Span = undefined;
    const found = gapsOf(&unit, &out);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqual(@as(u32, 0x2001_0000), found[1].base);
    try std.testing.expectEqual(background.limits.top, found[1].limit);
}

test "a disabled MPU has no background at all" {
    const unit = test_mpu.Mpu{};
    try std.testing.expect(!background.refuses(&unit, false));
    try std.testing.expect(!background.refuses(&unit, true));
}

test "without PRIVDEFENA the background is refused to everyone" {
    var unit = test_mpu.Mpu{};
    unit.ctrl = test_mpu.field.ctrl_enable;
    try std.testing.expect(background.refuses(&unit, false));
    try std.testing.expect(background.refuses(&unit, true));
}

test "PRIVDEFENA hands the default map to privileged code only" {
    var unit = test_mpu.Mpu{};
    unit.ctrl = test_mpu.field.ctrl_enable | test_mpu.field.ctrl_privdefena;
    try std.testing.expect(!background.refuses(&unit, true));
    try std.testing.expect(background.refuses(&unit, false));
}
