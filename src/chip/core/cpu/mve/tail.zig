//! Tail predication (RA8EMU-236): the arithmetic behind DLSTP, WLSTP, LETP
//! and VCTP, as pure functions over LR, FPSCR.LTPSIZE and VPR, following
//! the Arm ARM (DDI0553) pseudocode for LE/LETP, VCTP and the element mask
//! (GetCurInstrBeat).
//!
//! LTPSIZE is the element size of the loop as log2 of its bytes (0 byte,
//! 1 halfword, 2 word, 3 doubleword); 4 means no tail predication. Inside a
//! tail-predicated loop LR counts elements still to process, so the last
//! iteration masks every element past LR.
const std = @import("std");

const Vpr = @import("predicate.zig").Vpr;

const chip_root = @import("../../../root.zig");

/// LTPSIZE when no tail-predicated loop is running.
pub const none: u3 = 4;

/// Elements in one 128-bit vector at element size `ltpsize`.
fn perVector(ltpsize: u3) u32 {
    return @as(u32, 1) << @intCast(4 - @as(u4, @min(ltpsize, none)));
}

/// The low `bytes` bits of a P0-shaped mask set.
fn lowBits(bytes: u32) u16 {
    if (bytes >= 16) return 0xFFFF;
    return @intCast((@as(u32, 1) << @intCast(bytes)) - 1);
}

/// The P0-shaped mask tail predication leaves active: every byte unless a
/// loop is running and LR has fewer elements left than a vector holds.
pub fn mask(ltpsize: u3, lr: u32) u16 {
    if (ltpsize >= none or lr > perVector(ltpsize)) return 0xFFFF;
    return lowBits(lr << ltpsize);
}

/// VCTP's predicate before it merges into VPR: the first `rn` elements of
/// size `size` active, the rest clear.
fn vctpMask(size: u2, rn: u32) u16 {
    if (rn >= perVector(size)) return 0xFFFF;
    return lowBits(rn << size);
}

/// VCTP: P0 takes the predicate on the bytes this instruction executes
/// (`beats`, the ECI view as a P0-shaped mask), ANDed with the element
/// mask in force (`active`); bytes it does not execute keep their P0 bit.
pub fn vctp(vpr: Vpr, size: u2, rn: u32, active: u16, beats: u16) Vpr {
    const fresh = vctpMask(size, rn) & active;
    var out = vpr;
    out.p0 = (vpr.p0 & ~beats) | (fresh & beats);
    return out;
}

/// What DLSTP and WLSTP leave: LR the element count, LTPSIZE the element
/// size. WLSTP with a zero count skips the loop and leaves both alone.
pub const Start = struct {
    lr: u32,
    ltpsize: u3,
    enter: bool,
};

pub fn start(size: u2, count: u32, while_form: bool, lr: u32, ltpsize: u3) Start {
    if (while_form and count == 0) return .{ .lr = lr, .ltpsize = ltpsize, .enter = false };
    return .{ .lr = count, .ltpsize = size, .enter = true };
}

/// What LETP leaves: another iteration with LR down one vector of
/// elements, or the exit with LR untouched and LTPSIZE back to 4.
pub const End = struct {
    lr: u32,
    ltpsize: u3,
    again: bool,
};

pub fn end(lr: u32, ltpsize: u3) End {
    const step = perVector(ltpsize);
    if (lr <= step) return .{ .lr = lr, .ltpsize = none, .again = false };
    return .{ .lr = lr - step, .ltpsize = ltpsize, .again = true };
}

const tail = @This();

const test_Vpr = chip_root.core.cpu.mve.predicate.Vpr;

test "elements per vector for each LTPSIZE" {
    const want = [_]u32{ 16, 8, 4, 2, 1 };
    for (want, 0..) |n, size| {
        try std.testing.expectEqual(n, tail.perVector(@intCast(size)));
    }
}

test "the element mask is full outside a loop and before the last iteration" {
    try std.testing.expectEqual(@as(u16, 0xFFFF), tail.mask(tail.none, 0));
    try std.testing.expectEqual(@as(u16, 0xFFFF), tail.mask(2, 5));
    try std.testing.expectEqual(@as(u16, 0xFFFF), tail.mask(2, 4));
}

test "the last iteration keeps only LR elements" {
    try std.testing.expectEqual(@as(u16, 0x0FFF), tail.mask(2, 3));
    try std.testing.expectEqual(@as(u16, 0x003F), tail.mask(1, 3));
    try std.testing.expectEqual(@as(u16, 0x00FF), tail.mask(3, 1));
    try std.testing.expectEqual(@as(u16, 0x7FFF), tail.mask(0, 15));
    try std.testing.expectEqual(@as(u16, 0), tail.mask(0, 0));
}

test "VCTP's predicate for each element size" {
    try std.testing.expectEqual(@as(u16, 0x001F), tail.vctpMask(0, 5));
    try std.testing.expectEqual(@as(u16, 0x003F), tail.vctpMask(1, 3));
    try std.testing.expectEqual(@as(u16, 0x000F), tail.vctpMask(2, 1));
    try std.testing.expectEqual(@as(u16, 0x00FF), tail.vctpMask(3, 1));
    try std.testing.expectEqual(@as(u16, 0xFFFF), tail.vctpMask(2, 100));
    try std.testing.expectEqual(@as(u16, 0xFFFF), tail.vctpMask(0, 0xFFFF_FFFF));
    try std.testing.expectEqual(@as(u16, 0), tail.vctpMask(1, 0));
}

test "VCTP writes P0 and keeps the VPT masks" {
    const vpr: test_Vpr = .{ .p0 = 0xAAAA, .mask01 = 0b1000, .mask23 = 0b1000 };
    const out = tail.vctp(vpr, 2, 3, 0xFFFF, 0xFFFF);
    try std.testing.expectEqual(@as(u16, 0x0FFF), out.p0);
    try std.testing.expectEqual(@as(u4, 0b1000), out.mask01);
    try std.testing.expectEqual(@as(u4, 0b1000), out.mask23);
}

test "VCTP ANDs with the mask in force and leaves unexecuted beats alone" {
    const vpr: test_Vpr = .{ .p0 = 0xAAAA };
    try std.testing.expectEqual(@as(u16, 0x000F), tail.vctp(vpr, 2, 3, 0x000F, 0xFFFF).p0);
    try std.testing.expectEqual(@as(u16, 0x0F0F), tail.vctp(vpr, 2, 3, 0x0F0F, 0xFFFF).p0);
    try std.testing.expectEqual(@as(u16, 0xAAFF), tail.vctp(vpr, 2, 3, 0xFFFF, 0x00FF).p0);
}

test "DLSTP and WLSTP load LR and LTPSIZE; WLSTP skips an empty loop" {
    const d = tail.start(2, 10, false, 99, tail.none);
    try std.testing.expectEqual(tail.Start{ .lr = 10, .ltpsize = 2, .enter = true }, d);
    const w = tail.start(2, 0, true, 99, tail.none);
    try std.testing.expectEqual(tail.Start{ .lr = 99, .ltpsize = tail.none, .enter = false }, w);
    const z = tail.start(1, 0, false, 99, tail.none);
    try std.testing.expectEqual(tail.Start{ .lr = 0, .ltpsize = 1, .enter = true }, z);
}

test "a 10-word loop runs 4, 4, then 2 masked elements and resets LTPSIZE" {
    var lr: u32 = 10;
    var ltpsize: u3 = 2;
    var masks: [3]u16 = undefined;
    var iterations: usize = 0;
    while (true) {
        masks[iterations] = tail.mask(ltpsize, lr);
        iterations += 1;
        const e = tail.end(lr, ltpsize);
        lr = e.lr;
        ltpsize = e.ltpsize;
        if (!e.again) break;
    }
    try std.testing.expectEqual(@as(usize, 3), iterations);
    try std.testing.expectEqualSlices(u16, &.{ 0xFFFF, 0xFFFF, 0x00FF }, &masks);
    try std.testing.expectEqual(@as(u32, 2), lr);
    try std.testing.expectEqual(tail.none, ltpsize);
}

test "LETP on an exact multiple exits with LR at one vector" {
    const e = tail.end(16, 0);
    try std.testing.expectEqual(tail.End{ .lr = 16, .ltpsize = tail.none, .again = false }, e);
}
