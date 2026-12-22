//! Region diffing and Blake3 hashing over normalized saved memory.
const std = @import("std");

const sm = @import("state_memory.zig");

const Mask = sm.Mask;
const Parsed = sm.Parsed;
const Region = sm.Region;
const Spot = sm.Spot;
const max_regions = sm.max_regions;
const page = sm.page;

fn sortedRegions(parsed: Parsed) struct { items: [max_regions]Region, len: usize } {
    var out: [max_regions]Region = undefined;
    @memcpy(out[0..parsed.len], parsed.list());
    std.mem.sort(Region, out[0..parsed.len], {}, struct {
        fn less(_: void, x: Region, y: Region) bool {
            return x.base < y.base;
        }
    }.less);
    return .{ .items = out, .len = parsed.len };
}

fn savedPage(region: ?Region, offset: u32) ?[]const u8 {
    const r = region orelse return null;
    if (offset >= r.len) return null;
    return sm.saved(r, offset);
}

fn diffPageBytes(page_base: u32, size: u32, in_a: ?[]const u8, in_b: ?[]const u8, mask: Mask, peer: Mask) ?Spot {
    for (0..size) |i| {
        const addr = page_base +% @as(u32, @intCast(i));
        const raw_a: u8 = if (in_a) |bytes| bytes[i] else 0;
        const raw_b: u8 = if (in_b) |bytes| bytes[i] else 0;
        if (!mask.cell(addr, raw_a).eql(peer.cell(addr, raw_b))) {
            return .{ .address = addr, .expected = raw_a, .actual = raw_b };
        }
    }
    return null;
}

fn diffRegions(a: ?Region, b: ?Region, mask: Mask) ?Spot {
    const base = if (a) |ra| ra.base else b.?.base;
    const len = @max(if (a) |ra| ra.len else 0, if (b) |rb| rb.len else 0);
    const peer = mask.flipped();
    var offset: u32 = 0;
    while (offset < len) : (offset += page) {
        const size: u32 = @min(page, len - offset);
        const in_a = savedPage(a, offset);
        const in_b = savedPage(b, offset);
        const page_base = base +% offset;
        if (in_a == null and in_b == null and
            mask.zeroPageClean(page_base, size) and peer.zeroPageClean(page_base, size)) continue;
        if (diffPageBytes(page_base, size, in_a, in_b, mask, peer)) |spot| return spot;
    }
    return null;
}

fn diffSingleRegion(region: Region, is_expected: bool, mask: Mask) ?Spot {
    if (!mask.isOwnExtraWindow(region.base, region.len)) return .{ .address = region.base, .expected = 0, .actual = 0 };
    return if (is_expected) diffRegions(region, null, mask) else diffRegions(null, region, mask);
}

fn stepRegionDiff(sa: []const Region, sb: []const Region, ia: *usize, ib: *usize, mask: Mask) ?Spot {
    const take_a = ia.* < sa.len and (ib.* >= sb.len or sa[ia.*].base <= sb[ib.*].base);
    const take_b = ib.* < sb.len and (ia.* >= sa.len or sb[ib.*].base <= sa[ia.*].base);
    if (take_a and take_b) {
        const a = sa[ia.*];
        const b = sb[ib.*];
        ia.* += 1;
        ib.* += 1;
        if (a.len != b.len) return .{ .address = a.base, .expected = 0, .actual = 0 };
        return diffRegions(a, b, mask);
    }
    if (take_a) {
        ia.* += 1;
        return diffSingleRegion(sa[ia.* - 1], true, mask);
    }
    ib.* += 1;
    return diffSingleRegion(sb[ib.* - 1], false, mask);
}

/// Lowest address where `expected` (under `mask`) and `actual` (under
/// `mask.flipped()`) differ, or null when they digest alike.
pub fn firstDifference(expected: Parsed, actual: Parsed, mask: Mask) ?Spot {
    const sa = sortedRegions(expected);
    const sb = sortedRegions(actual);
    var ia: usize = 0;
    var ib: usize = 0;
    while (ia < sa.len or ib < sb.len) {
        if (stepRegionDiff(sa.items[0..sa.len], sb.items[0..sb.len], &ia, &ib, mask)) |spot| return spot;
    }
    return null;
}

fn hashRegionPage(
    hasher: *std.crypto.hash.Blake3,
    region: Region,
    offset: u32,
    mask: Mask,
    flags: *[page / 8]u8,
    bytes: *[page]u8,
) void {
    const size: u32 = @min(page, region.len - offset);
    const page_base = region.base +% offset;
    const in_page = sm.saved(region, offset);
    if (in_page == null and mask.zeroPageClean(page_base, size)) return;
    const flag_len: usize = (size + 7) / 8;
    @memset(flags[0..flag_len], 0);
    var any = false;
    for (0..size) |i| {
        const raw: u8 = if (in_page) |p| p[i] else 0;
        const c = mask.cell(page_base +% @as(u32, @intCast(i)), raw);
        bytes[i] = c.byte;
        if (c.mutated) flags[i / 8] |= @as(u8, 1) << @intCast(i % 8);
        any = any or c.mutated or c.byte != 0;
    }
    if (!any) return;
    hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, page_base)));
    hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, size)));
    hasher.update(flags[0..flag_len]);
    hasher.update(bytes[0..size]);
}

/// Feeds `parsed` into `hasher` under `mask`. `expected` under `mask` and
/// `actual` under `mask.flipped()` digest alike iff `firstDifference` is null.
pub fn hash(hasher: *std.crypto.hash.Blake3, parsed: Parsed, mask: Mask) void {
    const sorted = sortedRegions(parsed);
    for (sorted.items[0..sorted.len]) |region| {
        if (mask.isOwnExtraWindow(region.base, region.len)) continue;
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, region.base)));
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, region.len)));
    }
    hasher.update(&[_]u8{0xFF});
    var flags: [page / 8]u8 = undefined;
    var bytes: [page]u8 = undefined;
    for (sorted.items[0..sorted.len]) |region| {
        var offset: u32 = 0;
        while (offset < region.len) : (offset += page) {
            hashRegionPage(hasher, region, offset, mask, &flags, &bytes);
        }
    }
    hasher.update(parsed.tail);
}
