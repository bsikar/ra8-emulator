//! MVE contiguous loads and stores, VLDRB/VLDRH/VLDRW and VSTRB/VSTRH/
//! VSTRW with elements as wide as memory (RA8EMU-25), from their
//! pseudocode in the Arm ARM (DDI0553). The offset is imm7 scaled by the
//! element size; P picks pre-indexing (the offset address is the start)
//! over post-indexing (the base is), and W writes the offset address back
//! to Rn whatever the predicate says. Element e sits at start + e * size.
//! A load zeroes the elements the predicate leaves inactive and a store
//! skips them, touching no memory for either. Form.size is the size in
//! memory: the widening loads (VLDRB.S16/U16/S32/U32, VLDRH.S32/U32) and
//! narrowing stores (VSTRB.16/32, VSTRH.32) step by it and scale imm7 by
//! it, and `element` converts between the memory and register widths.
const std = @import("std");

const predicate = @import("../predicate.zig");
const qreg = @import("../qreg.zig");
pub const vectors = @import("vectors.zig");
pub const wide_vectors = @import("wide_vectors.zig");

const Size = qreg.Size;

pub const Form = struct { base: u32, imm7: u7, size: Size, add: bool, pre: bool, wback: bool };

pub const Plan = struct { start: u32, wback: ?u32 };

/// Bytes per element.
pub fn bytes(size: Size) u3 {
    return @intCast(qreg.bits(size) / 8);
}

/// Where the transfer starts and what Rn becomes.
pub fn plan(f: Form) Plan {
    const offset: u32 = @as(u32, f.imm7) * bytes(f.size);
    const moved = if (f.add) f.base +% offset else f.base -% offset;
    return .{ .start = if (f.pre) moved else f.base, .wback = if (f.wback) moved else null };
}

/// The address of element `e`.
pub fn address(start: u32, size: Size, e: u8) u32 {
    return start +% @as(u32, e) * bytes(size);
}

/// `loaded` with every element the mask leaves inactive cleared to zero.
fn zeroInactive(loaded: u128, mask: u16, size: Size) u128 {
    var out: u128 = 0;
    for (0..qreg.lanes(size)) |k| {
        const e: u8 = @intCast(k);
        if (predicate.active(mask, size, e)) out = qreg.setElem(out, size, e, qreg.elem(loaded, size, e));
    }
    return out;
}

/// One element crossing between memory and a wider register lane.
pub const Element = struct { value: u32, msize: Size, signed: bool, store: bool };

/// A store keeps the low msize bits; a load sign- or zero-extends them.
/// A word in memory fills the lane as it is.
pub fn element(c: Element) u32 {
    if (c.msize == .word) return c.value;
    const width: u5 = @intCast(qreg.bits(c.msize));
    const low = c.value & ((@as(u32, 1) << width) - 1);
    if (c.store or !c.signed or low >> (width - 1) == 0) return low;
    return low | ~((@as(u32, 1) << width) - 1);
}

const contiguous = @This();

test "the offset scales by the element size" {
    const p = contiguous.plan(.{ .base = 0x100, .imm7 = 3, .size = .word, .add = true, .pre = true, .wback = false });
    try std.testing.expectEqual(@as(u32, 0x10C), p.start);
    try std.testing.expectEqual(@as(?u32, null), p.wback);
}

test "post-indexing starts at the base and writes the offset address back" {
    const p = contiguous.plan(.{ .base = 0x100, .imm7 = 2, .size = .half, .add = false, .pre = false, .wback = true });
    try std.testing.expectEqual(@as(u32, 0x100), p.start);
    try std.testing.expectEqual(@as(?u32, 0xFC), p.wback);
}

test "element addresses step by the element size" {
    try std.testing.expectEqual(@as(u32, 0x10E), contiguous.address(0x100, .half, 7));
    try std.testing.expectEqual(@as(u32, 0x10C), contiguous.address(0x100, .word, 3));
}

test "inactive elements read as zero" {
    try std.testing.expectEqual(@as(u128, 0x0000_2222), contiguous.zeroInactive(0x1111_2222, 0x0003, .half));
    try std.testing.expectEqual(@as(u128, 0x33_00), contiguous.zeroInactive(0x33_44, 0x0002, .byte));
}

test "a signed load extends the sign bit of the memory width" {
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FF80),
        contiguous.element(.{ .value = 0x80, .msize = .byte, .signed = true, .store = false }),
    );
    try std.testing.expectEqual(
        @as(u32, 0x0000_8000),
        contiguous.element(.{ .value = 0x8000, .msize = .half, .signed = false, .store = false }),
    );
}

test "a word in memory passes through whole" {
    try std.testing.expectEqual(
        @as(u32, 0x8000_0001),
        contiguous.element(.{ .value = 0x8000_0001, .msize = .word, .signed = true, .store = false }),
    );
}

test "a narrowing store drops the bits above the memory width" {
    try std.testing.expectEqual(
        @as(u32, 0xEF),
        contiguous.element(.{ .value = 0xDEAD_BEEF, .msize = .byte, .signed = true, .store = true }),
    );
}

test {
    _ = vectors;
    _ = wide_vectors;
}
