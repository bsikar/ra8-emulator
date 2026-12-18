//! The DRW spatial limiters: which pixels of the bounding box the engine is
//! allowed to touch.
//!
//! drw.zig scans a bounding box; this decides, per pixel, whether the box is
//! actually painted there. Six edge limiters (HUM Ch 62.2.10-62.2.12,
//! LnSTART/LnXADD/LnYADD pp 3698-3699) each carry a linear form
//!
//!     value(x, y) = START + x * XADD + y * YADD
//!
//! in the 4-bit sub-pixel fixed point the HAL writes (ra8_drw_regs.h,
//! `k_ra8_drw_subpixel_unit` = 16). A limiter admits the half-plane where its
//! value is not negative, and CONTROL's union bits combine the six into one
//! answer down a fixed tree (HUM Ch 62.2.1 p 3689): L1/L2 -> A, L3/L4 -> B,
//! L5/L6 -> D, A/B -> C, C/D -> the final coverage. Every pair intersects
//! unless its UNION bit is set.
//!
//! That is the whole of what a line or a triangle is on this engine: four
//! perpendicular limiters for a stroke (ra8_drw_draw.c
//! `internal_program_line_limiters`, HUM Ch 62.4.4 p 3725), three edges for a
//! triangle. dev declined every one of them, so a firmware that drew anything
//! but an axis-aligned rectangle came back to a blank framebuffer.
//!
//! Two parts of the block are deliberately left out rather than guessed at,
//! because inventing pixels is the divergence this tree exists to prevent:
//!
//!   * QUAD1/2/3, the quadratic coupling that turns a limiter pair into a
//!     curve. It is a different evaluation, not a harder one, and no in-tree
//!     primitive programs it. drw.zig declines a render that enables one.
//!   * The anti-aliased edge. With LIMnTHRESHOLD clear the engine spreads
//!     coverage across the sub-pixel band at the boundary; the bench sweeps
//!     recorded in board_periph_drw.c on dev saw that coverage arrive as
//!     alpha 0x01-0x02 rather than a clean ramp, which no linear reading of
//!     HUM Ch 62.6.2.1 predicts. So the test here is the hard one either way,
//!     and every pixel that lands inside the boundary band is counted, so a
//!     run says how much of its picture sits where the two would differ.

const std = @import("std");

/// Register byte offsets, each the first of a run of six (ra8_drw_regs.h).
pub const off = struct {
    pub const start: u32 = 0x010;
    pub const xadd: u32 = 0x028;
    pub const yadd: u32 = 0x040;
    pub const band1: u32 = 0x058;
    pub const band2: u32 = 0x05C;
    pub const stride: u32 = 4;
};

/// CONTROL, the geometry control register (HUM Ch 62.2.1 p 3689).
pub const control = struct {
    pub const enables: u32 = 0x3F;
    pub const quads: u32 = 0x7 << 6;
    pub const thresholds: u32 = 0x3F << 9;
    pub const band1: u32 = 1 << 15;
    pub const band2: u32 = 1 << 16;
    pub const union12: u32 = 1 << 17;
    pub const union34: u32 = 1 << 18;
    pub const union56: u32 = 1 << 19;
    pub const union_ab: u32 = 1 << 20;
    pub const union_cd: u32 = 1 << 21;
};

/// One pixel is sixteen sub-pixels (ra8_drw_regs.h `ra8_drw_subpixel_t`).
const subpixel = struct {
    pub const shift: u5 = 4;
    pub const unit: i64 = 1 << shift;
};

pub const count: usize = 6;

/// One edge: the linear form and the band width that may narrow it.
const Limiter = struct {
    start: i32 = 0,
    xadd: i32 = 0,
    yadd: i32 = 0,
    /// L1BAND / L2BAND, in sub-pixels. Only limiters 1 and 2 have one.
    band: u32 = 0,

    /// The limiter's value at a pixel, in sub-pixels.
    pub fn value(self: Limiter, x: u32, y: u32) i64 {
        return @as(i64, self.start) +
            @as(i64, self.xadd) * @as(i64, x) +
            @as(i64, self.yadd) * @as(i64, y);
    }

    /// Whether the pixel is admitted. A band turns the half-plane into a
    /// slab of that width, which is how a stroke gets its thickness.
    pub fn admits(self: Limiter, x: u32, y: u32, banded: bool) bool {
        const at = self.value(x, y);
        if (at < 0) return false;
        if (banded and self.band != 0 and at >= @as(i64, self.band)) return false;
        return true;
    }

    /// Whether the pixel sits within one sub-pixel of the boundary, where an
    /// anti-aliased engine would paint partial coverage and this one does
    /// not.
    pub fn onEdge(self: Limiter, x: u32, y: u32) bool {
        const at = self.value(x, y);
        return at >= -subpixel.unit and at < subpixel.unit;
    }
};

/// The six limiters and the tree CONTROL folds them down.
pub const Set = struct {
    edges: [count]Limiter = @splat(Limiter{}),

    /// Take a register write. Returns false when the offset is not one of
    /// this set's, so the caller can keep its own switch small.
    pub fn latch(self: *Set, offset: u32, value: u32) bool {
        const signed: i32 = @bitCast(value);
        if (index(offset, off.start)) |n| {
            self.edges[n].start = signed;
            return true;
        }
        if (index(offset, off.xadd)) |n| {
            self.edges[n].xadd = signed;
            return true;
        }
        if (index(offset, off.yadd)) |n| {
            self.edges[n].yadd = signed;
            return true;
        }
        switch (offset) {
            off.band1 => self.edges[0].band = value,
            off.band2 => self.edges[1].band = value,
            else => return false,
        }
        return true;
    }

    /// What this set holds for a register, so a narrow store keeps the lanes
    /// it does not name. Null when the offset is not one of this set's, the
    /// same seam `latch` answers on.
    pub fn held(self: *const Set, offset: u32) ?u32 {
        if (index(offset, off.start)) |n| return @bitCast(self.edges[n].start);
        if (index(offset, off.xadd)) |n| return @bitCast(self.edges[n].xadd);
        if (index(offset, off.yadd)) |n| return @bitCast(self.edges[n].yadd);
        return switch (offset) {
            off.band1 => self.edges[0].band,
            off.band2 => self.edges[1].band,
            else => null,
        };
    }

    /// Whether the configuration limits anything at all. A render with no
    /// enable set is the plain bounding box, the case dev always handled.
    pub fn active(ctl: u32) bool {
        return ctl & control.enables != 0;
    }

    /// The final coverage answer for one pixel.
    pub fn admits(self: *const Set, ctl: u32, x: u32, y: u32) bool {
        const a = self.pair(ctl, 0, ctl & control.union12 != 0, x, y);
        const b = self.pair(ctl, 2, ctl & control.union34 != 0, x, y);
        const d = self.pair(ctl, 4, ctl & control.union56 != 0, x, y);
        const c = combine(a, b, ctl & control.union_ab != 0);
        return combine(c, d, ctl & control.union_cd != 0) orelse true;
    }

    /// Whether any enabled limiter puts this pixel on its boundary band.
    pub fn onEdge(self: *const Set, ctl: u32, x: u32, y: u32) bool {
        for (self.edges, 0..) |edge, n| {
            if (ctl & (@as(u32, 1) << @intCast(n)) == 0) continue;
            if (edge.onEdge(x, y)) return true;
        }
        return false;
    }

    /// One rung of the tree: two neighbouring limiters, or whichever of them
    /// is enabled, or no opinion when neither is.
    fn pair(self: *const Set, ctl: u32, first: usize, unite: bool, x: u32, y: u32) ?bool {
        return combine(
            self.one(ctl, first, x, y),
            self.one(ctl, first + 1, x, y),
            unite,
        );
    }

    fn one(self: *const Set, ctl: u32, n: usize, x: u32, y: u32) ?bool {
        if (ctl & (@as(u32, 1) << @intCast(n)) == 0) return null;
        const banded = switch (n) {
            0 => ctl & control.band1 != 0,
            1 => ctl & control.band2 != 0,
            else => false,
        };
        return self.edges[n].admits(x, y, banded);
    }
};

/// A disabled side contributes nothing, so it passes the other side through
/// unchanged rather than forcing the pair one way.
fn combine(left: ?bool, right: ?bool, unite: bool) ?bool {
    const l = left orelse return right;
    const r = right orelse return l;
    return if (unite) l or r else l and r;
}

fn index(offset: u32, base: u32) ?usize {
    if (offset < base or offset >= base + off.stride * count) return null;
    if ((offset - base) % off.stride != 0) return null;
    return (offset - base) / off.stride;
}

const limit = @This();

/// One pixel of the sub-pixel grid the HAL writes in.
const test_unit: i32 = @intCast(limit.subpixel.unit);

fn test_enables(mask: u32) u32 {
    return mask & limit.control.enables;
}

test "a limiter's value is its linear form in sub-pixels" {
    const edge = limit.Limiter{ .start = 3 * test_unit, .xadd = -test_unit, .yadd = 2 * test_unit };
    try std.testing.expectEqual(@as(i64, 3 * test_unit), edge.value(0, 0));
    try std.testing.expectEqual(@as(i64, 0), edge.value(3, 0));
    try std.testing.expectEqual(@as(i64, 2 * test_unit), edge.value(3, 1));
}

test "a limiter admits its own half-plane and nothing on the other side" {
    const edge = limit.Limiter{ .start = 0, .xadd = test_unit };
    try std.testing.expect(edge.admits(0, 0, false));
    try std.testing.expect(edge.admits(4, 0, false));
    const facing = limit.Limiter{ .start = 0, .xadd = -test_unit };
    try std.testing.expect(facing.admits(0, 0, false));
    try std.testing.expect(!facing.admits(1, 0, false));
}

test "a band narrows the half-plane to a slab of that width" {
    const edge = limit.Limiter{ .start = 0, .xadd = test_unit, .band = 3 * @as(u32, @intCast(test_unit)) };
    try std.testing.expect(edge.admits(2, 0, true));
    try std.testing.expect(!edge.admits(3, 0, true));
    // With the band disabled the same limiter is an open half-plane again.
    try std.testing.expect(edge.admits(9, 0, false));
}

test "a band of zero does not close the half-plane" {
    const edge = limit.Limiter{ .start = 0, .xadd = test_unit, .band = 0 };
    try std.testing.expect(edge.admits(7, 0, true));
}

test "the boundary band is one sub-pixel either side of zero" {
    const edge = limit.Limiter{ .start = 0, .xadd = test_unit };
    try std.testing.expect(edge.onEdge(0, 0));
    try std.testing.expect(!edge.onEdge(1, 0));
}

test "a set with no enable has no opinion" {
    const set = limit.Set{};
    try std.testing.expect(!limit.Set.active(0));
    try std.testing.expect(set.admits(0, 5, 5));
}

test "latch takes the six starts, x adds, y adds and the two bands" {
    var set = limit.Set{};
    try std.testing.expect(set.latch(limit.off.start + 8, 7));
    try std.testing.expect(set.latch(limit.off.xadd + 20, 9));
    try std.testing.expect(set.latch(limit.off.yadd + 4, 11));
    try std.testing.expect(set.latch(limit.off.band2, 32));
    try std.testing.expectEqual(@as(i32, 7), set.edges[2].start);
    try std.testing.expectEqual(@as(i32, 9), set.edges[5].xadd);
    try std.testing.expectEqual(@as(i32, 11), set.edges[1].yadd);
    try std.testing.expectEqual(@as(u32, 32), set.edges[1].band);
}

test "latch leaves an offset that is not a limiter's alone" {
    var set = limit.Set{};
    try std.testing.expect(!set.latch(0x078, 1));
    try std.testing.expect(!set.latch(limit.off.start - 4, 1));
    try std.testing.expect(!set.latch(limit.off.start + 2, 1));
}

test "latch reads a start as signed, so an edge can face the other way" {
    var set = limit.Set{};
    _ = set.latch(limit.off.xadd, @bitCast(@as(i32, -test_unit)));
    try std.testing.expectEqual(@as(i32, -test_unit), set.edges[0].xadd);
}

test "two enabled limiters intersect by default" {
    var set = limit.Set{};
    set.edges[0] = .{ .start = 0, .xadd = test_unit };
    set.edges[1] = .{ .start = 2 * test_unit, .xadd = -test_unit };
    const ctl = test_enables(0x3);
    try std.testing.expect(set.admits(ctl, 1, 0));
    try std.testing.expect(!set.admits(ctl, 3, 0));
}

test "UNION12 takes either side of the pair" {
    var set = limit.Set{};
    set.edges[0] = .{ .start = -2 * test_unit, .xadd = test_unit };
    set.edges[1] = .{ .start = 0, .xadd = -test_unit };
    const ctl = test_enables(0x3) | limit.control.union12;
    try std.testing.expect(set.admits(ctl, 0, 0));
    try std.testing.expect(set.admits(ctl, 4, 0));
    try std.testing.expect(!set.admits(ctl, 1, 0));
}

test "an enabled limiter beside a disabled one decides the pair alone" {
    var set = limit.Set{};
    set.edges[0] = .{ .start = 0, .xadd = test_unit };
    set.edges[1] = .{ .start = -test_unit };
    const ctl = test_enables(0x1);
    try std.testing.expect(set.admits(ctl, 0, 0));
}

test "the three pairs fold through A, B and D into one answer" {
    var set = limit.Set{};
    // A quad box: x >= 1, x <= 3, y >= 1, y <= 3.
    set.edges[0] = .{ .start = -test_unit, .xadd = test_unit };
    set.edges[1] = .{ .start = 3 * test_unit, .xadd = -test_unit };
    set.edges[2] = .{ .start = -test_unit, .yadd = test_unit };
    set.edges[3] = .{ .start = 3 * test_unit, .yadd = -test_unit };
    const ctl = test_enables(0xF);
    try std.testing.expect(set.admits(ctl, 2, 2));
    try std.testing.expect(!set.admits(ctl, 0, 2));
    try std.testing.expect(!set.admits(ctl, 2, 4));
}

test "UNIONAB unites the two pairs" {
    var set = limit.Set{};
    set.edges[0] = .{ .start = -2 * test_unit, .xadd = test_unit };
    set.edges[2] = .{ .start = -2 * test_unit, .yadd = test_unit };
    const ctl = test_enables(0x5) | limit.control.union_ab;
    try std.testing.expect(set.admits(ctl, 3, 0));
    try std.testing.expect(set.admits(ctl, 0, 3));
    try std.testing.expect(!set.admits(ctl, 0, 0));
}

test "UNIONCD brings the third pair in" {
    var set = limit.Set{};
    set.edges[0] = .{ .start = -4 * test_unit, .xadd = test_unit };
    set.edges[4] = .{ .start = 0, .xadd = -test_unit };
    const ctl = test_enables(0x11) | limit.control.union_cd;
    try std.testing.expect(set.admits(ctl, 0, 0));
    try std.testing.expect(set.admits(ctl, 5, 0));
    try std.testing.expect(!set.admits(ctl, 2, 0));
}

test "a band only applies where CONTROL asks for it" {
    var set = limit.Set{};
    set.edges[0] = .{ .start = 0, .xadd = test_unit, .band = 2 * @as(u32, @intCast(test_unit)) };
    try std.testing.expect(set.admits(test_enables(0x1), 5, 0));
    try std.testing.expect(!set.admits(test_enables(0x1) | limit.control.band1, 5, 0));
}

test "onEdge names only the enabled limiters' boundaries" {
    var set = limit.Set{};
    set.edges[0] = .{ .start = 0, .xadd = test_unit };
    set.edges[1] = .{ .start = 0, .xadd = test_unit };
    try std.testing.expect(set.onEdge(test_enables(0x1), 0, 0));
    try std.testing.expect(!set.onEdge(test_enables(0x1), 2, 0));
    try std.testing.expect(!set.onEdge(0, 0, 0));
}

test "a triangle is three intersecting edges" {
    var set = limit.Set{};
    // x >= 0, y >= 0, x + y <= 4.
    set.edges[0] = .{ .xadd = test_unit };
    set.edges[1] = .{ .yadd = test_unit };
    set.edges[2] = .{ .start = 4 * test_unit, .xadd = -test_unit, .yadd = -test_unit };
    const ctl = test_enables(0x7);
    try std.testing.expect(set.admits(ctl, 0, 0));
    try std.testing.expect(set.admits(ctl, 4, 0));
    try std.testing.expect(set.admits(ctl, 1, 3));
    try std.testing.expect(!set.admits(ctl, 3, 3));
}

test "a set answers what it holds for a register, and nothing for another's" {
    var set = limit.Set{};
    _ = set.latch(limit.off.start + limit.off.stride, 0xDEAD_BEEF);
    _ = set.latch(limit.off.band1, 24);
    try std.testing.expectEqual(@as(?u32, 0xDEAD_BEEF), set.held(limit.off.start + limit.off.stride));
    try std.testing.expectEqual(@as(?u32, 24), set.held(limit.off.band1));
    try std.testing.expectEqual(@as(?u32, 0), set.held(limit.off.yadd));
    try std.testing.expectEqual(@as(?u32, null), set.held(0x078));
}

test "what a set holds is what latch put there, sign and all" {
    var set = limit.Set{};
    _ = set.latch(limit.off.xadd, @bitCast(@as(i32, -test_unit)));
    try std.testing.expectEqual(@as(?u32, @bitCast(@as(i32, -test_unit))), set.held(limit.off.xadd));
}
