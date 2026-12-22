//! Compares saved memory against each image's own loaded bytes.
//! At read-only/load-copy addresses without an in-place writable variable,
//! unchanged initial bytes normalize to clean; writes retain their mutated value.
//! An absent image byte uses the backing region's reset byte. Other bytes compare raw.
const std = @import("std");

const elf = @import("ra8_board").image.elf;
const external_port = @import("ra8_chip").core.cpu.memory.external_port;
const memmap = @import("ra8_chip").core.memmap;
const option_window = @import("ra8_chip").periph.mram.option_window;
const otp_window = @import("ra8_chip").periph.mram.otp.window;
const test_ra8_board = @import("ra8_board");
const test_ra8_chip = @import("ra8_chip");

pub const page: u32 = 0x1000;
pub const max_regions: usize = 48;
pub const ospi_base: u32 = external_port.Kind.ospi.base();
const ospi_max: u32 = external_port.ospi_max;

pub const Error = error{ Truncated, BadValue };

/// One saved region: its pages are the `count` offset-and-bytes entries
/// that start at `pages`.
pub const Region = struct {
    base: u32,
    len: u32,
    count: u32,
    pages: []const u8,
};

/// The regions of a memory section and the bytes after them.
pub const Parsed = struct {
    regions: [max_regions]Region = undefined,
    len: usize = 0,
    tail: []const u8 = &.{},

    pub fn list(self: *const Parsed) []const Region {
        return self.regions[0..self.len];
    }
};

fn int(payload: []const u8, at: *usize) Error!u32 {
    if (payload.len - at.* < 4) return Error.Truncated;
    defer at.* += 4;
    return std.mem.readInt(u32, payload[at.*..][0..4], .little);
}

pub fn parse(payload: []const u8) Error!Parsed {
    var out: Parsed = .{};
    var at: usize = 0;
    const count = try int(payload, &at);
    if (count > max_regions) return Error.BadValue;
    for (0..count) |_| {
        const base = try int(payload, &at);
        const len = try int(payload, &at);
        const pages = try int(payload, &at);
        const start = at;
        for (0..pages) |_| {
            const offset = try int(payload, &at);
            if (offset >= len) return Error.BadValue;
            const size: usize = @min(page, len - offset);
            if (payload.len - at < size) return Error.Truncated;
            at += size;
        }
        out.regions[out.len] = .{ .base = base, .len = len, .count = pages, .pages = payload[start..at] };
        out.len += 1;
    }
    out.tail = payload[at..];
    return out;
}

const pf_w: u32 = 2;

/// Folds Non-Secure alias addresses onto the canonical Secure backing base
/// that snapshots store.
pub fn canonical(address: u32) u32 {
    if (address >= memmap.ns_mram_base and address < memmap.ns_mram_end) return address - memmap.ns_offset;
    if (address >= memmap.ns_sram_base and address < memmap.ns_sram_end) return address - memmap.ns_offset;
    if (address >= external_port.sdram_alias_base and
        address < external_port.sdram_alias_base + external_port.sdram_max)
    {
        return address - memmap.ns_offset;
    }
    return otp_window.canonical(address);
}

fn hasNsAlias(canon: u32) bool {
    return (canon >= memmap.mram_base and canon < memmap.mram_end) or
        (canon >= memmap.sram_base and canon < memmap.sram_end) or
        (canon >= memmap.sdram_base and canon < memmap.sdram_base + external_port.sdram_max);
}

/// The byte value a backing cell holds before any image segment writes it.
fn resetByte(canon: u32) u8 {
    if (option_window.isMapped(canon)) return 0xFF;
    if (canon >= ospi_base and canon < ospi_base + ospi_max) return 0xFF;
    return 0;
}

const ImageAt = union(enum) { none, writable, own: u8 };

fn programHeader(image: elf.Image, index: u16) ?*align(1) const elf.ProgramHeader {
    const head = image.header();
    if (index >= head.e_phnum or head.e_phentsize < @sizeOf(elf.ProgramHeader)) return null;
    const start = @as(usize, head.e_phoff) + @as(usize, index) * @as(usize, head.e_phentsize);
    if (start + @sizeOf(elf.ProgramHeader) > image.bytes.len) return null;
    const ph: *align(1) const elf.ProgramHeader = std.mem.bytesAsValue(
        elf.ProgramHeader,
        image.bytes[start..][0..@sizeOf(elf.ProgramHeader)],
    );
    return if (ph.p_type == elf.pt_load) ph else null;
}

fn hitOffset(seg_base: u32, seg_len: u32, canon: u32) ?usize {
    const end = @as(u64, seg_base) + seg_len;
    if (canon >= seg_base and @as(u64, canon) < end) return @intCast(canon - seg_base);
    if (hasNsAlias(canon)) {
        const alias = canon + memmap.ns_offset;
        if (alias >= seg_base and @as(u64, alias) < end) return @intCast(alias - seg_base);
    }
    return null;
}

fn spanOverlaps(seg_base: u32, seg_len: u32, canon_base: u32, size: u32) bool {
    if (seg_len == 0 or size == 0) return false;
    const s0: u64 = seg_base;
    const s1: u64 = s0 + seg_len;
    const a0: u64 = canon_base;
    if (a0 < s1 and a0 + size > s0) return true;
    if (hasNsAlias(canon_base)) {
        const b0: u64 = canon_base + memmap.ns_offset;
        if (b0 < s1 and b0 + size > s0) return true;
    }
    return false;
}

/// How `image` populates canonical `canon`: last covering PT_LOAD wins,
/// matching loader order.
fn imageAt(image: elf.Image, canon: u32) ImageAt {
    var i: u16 = image.segmentCount();
    while (i > 0) {
        i -= 1;
        const ph = programHeader(image, i) orelse continue;
        const hit = segmentImageAt(image, ph, canon);
        if (hit != .none) return hit;
    }
    return .none;
}

fn segmentImageAt(image: elf.Image, ph: anytype, canon: u32) ImageAt {
    if (segmentFileImageAt(image, ph, canon)) |hit| return hit;
    if (ph.p_flags & pf_w != 0 and ph.p_paddr == ph.p_vaddr and ph.p_memsz > ph.p_filesz) {
        if (hitOffset(ph.p_paddr, ph.p_memsz, canon) != null) return .writable;
    }
    return .none;
}

fn segmentFileImageAt(image: elf.Image, ph: anytype, canon: u32) ?ImageAt {
    if (ph.p_filesz == 0) return null;
    const off = hitOffset(ph.p_paddr, ph.p_filesz, canon) orelse return null;
    const pos = @as(usize, ph.p_offset) + off;
    if (pos >= image.bytes.len) return null;
    if (ph.p_flags & pf_w == 0 or ph.p_paddr != ph.p_vaddr) return .{ .own = image.bytes[pos] };
    return .writable;
}

pub fn overlapsLoaded(image: elf.Image, canon_base: u32, size: u32) bool {
    var i: u16 = 0;
    while (i < image.segmentCount()) : (i += 1) {
        const ph = programHeader(image, i) orelse continue;
        if (spanOverlaps(ph.p_paddr, ph.p_filesz, canon_base, size)) return true;
    }
    return false;
}

fn overlapsOwn(image: elf.Image, canon_base: u32, size: u32) bool {
    var i: u16 = 0;
    while (i < image.segmentCount()) : (i += 1) {
        const ph = programHeader(image, i) orelse continue;
        if (ph.p_flags & pf_w == 0 or ph.p_paddr != ph.p_vaddr) {
            if (spanOverlaps(ph.p_paddr, ph.p_filesz, canon_base, size)) return true;
        }
    }
    return false;
}

fn overlapsWritable(image: elf.Image, canon_base: u32, size: u32) bool {
    var i: u16 = 0;
    while (i < image.segmentCount()) : (i += 1) {
        const ph = programHeader(image, i) orelse continue;
        if (ph.p_flags & pf_w != 0 and ph.p_paddr == ph.p_vaddr) {
            const span = @max(ph.p_filesz, ph.p_memsz);
            if (spanOverlaps(ph.p_paddr, span, canon_base, size)) return true;
        }
    }
    return false;
}

/// Normalized observation of one guest byte under `Mask`.
const Cell = struct {
    mutated: bool = false,
    byte: u8 = 0,

    pub fn eql(self: Cell, other: Cell) bool {
        return self.mutated == other.mutated and self.byte == other.byte;
    }
};

/// Image pair for memory comparison: `a` is this stream's image (`expected`
/// in two-stream calls) and `b` is the peer stream's image (`actual`).
pub const Mask = struct {
    a: ?elf.Image,
    b: ?elf.Image,

    pub fn flipped(self: Mask) Mask {
        return .{ .a = self.b, .b = self.a };
    }

    /// Only CPU0 is rebuilt. CPU1's original bytes compare without any
    /// exclusions, including private addresses covered by CPU0's image.
    pub fn forCore(self: Mask, core: u8) Mask {
        return if (core == 0) self else .{ .a = null, .b = null };
    }

    /// Whether `address` sits in the read-only / load-copy domain where
    /// unmutated image bytes are normalized and post-load writes are flagged.
    pub fn skips(self: Mask, address: u32) bool {
        const canon = canonical(address);
        const va = if (self.a) |img| imageAt(img, canon) else .none;
        const vb = if (self.b) |img| imageAt(img, canon) else .none;
        if (va == .writable or vb == .writable) return false;
        return va == .own or vb == .own;
    }

    pub fn cell(self: Mask, address: u32, saved_byte: u8) Cell {
        const canon = canonical(address);
        const va = if (self.a) |img| imageAt(img, canon) else .none;
        const vb = if (self.b) |img| imageAt(img, canon) else .none;
        if (va == .writable or vb == .writable or (va == .none and vb == .none)) {
            return .{ .mutated = false, .byte = saved_byte };
        }
        const init: u8 = switch (va) {
            .own => |loaded| loaded,
            else => resetByte(canon),
        };
        if (saved_byte == init) return .{ .mutated = false, .byte = 0 };
        return .{ .mutated = true, .byte = saved_byte };
    }

    fn zeroPageClean(self: Mask, base: u32, size: u32) bool {
        const canon = canonical(base);
        if (option_window.overlapsMapped(canon, size)) return false;
        if (self.a) |img| if (overlapsLoaded(img, canon, size)) return false;
        return true;
    }

    /// Whether `[base, base + len)` is a dynamic extra window mapped solely
    /// for an image's read-only or load-copy segment.
    fn isOwnExtraWindow(self: Mask, base: u32, len: u32) bool {
        if (memmap.coversRam(base, len) or option_window.covers(base, len)) return false;
        if (base >= memmap.sdram_base and
            @as(u64, base) + len <= memmap.sdram_base + external_port.sdram_max) return false;
        const canon = canonical(base);
        if (self.a) |img| if (overlapsWritable(img, canon, len)) return false;
        if (self.b) |img| if (overlapsWritable(img, canon, len)) return false;
        const own_a = if (self.a) |img| overlapsOwn(img, canon, len) else false;
        const own_b = if (self.b) |img| overlapsOwn(img, canon, len) else false;
        return own_a or own_b;
    }
};

/// Walks a region's saved pages in offset order.
const Pages = struct {
    rest: []const u8,
    len: u32,

    pub fn init(region: Region) Pages {
        return .{ .rest = region.pages, .len = region.len };
    }

    pub fn next(self: *Pages) ?struct { offset: u32, bytes: []const u8 } {
        if (self.rest.len == 0) return null;
        const offset = std.mem.readInt(u32, self.rest[0..4], .little);
        const size: usize = @min(page, self.len - offset);
        const bytes = self.rest[4..][0..size];
        self.rest = self.rest[4 + size ..];
        return .{ .offset = offset, .bytes = bytes };
    }
};

pub fn saved(region: Region, offset: u32) ?[]const u8 {
    var pages = Pages.init(region);
    while (pages.next()) |entry| {
        if (entry.offset == offset) return entry.bytes;
        if (entry.offset > offset) return null;
    }
    return null;
}

pub const Spot = struct { address: u32, expected: u8, actual: u8 };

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
    return saved(r, offset);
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

/// Lowest address where `expected` (under `mask`) and `actual` (under
/// `mask.flipped()`) differ, or null when they digest alike.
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
    const in_page = saved(region, offset);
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

test "a rebuilt image's own code and flash copy are not a difference" {
    const code = try test_compare(rom_base, &.{ 1, 1, 1, 1 }, &.{ 2, 2, 2, 2 }, .{ 1, 2 }, .{ 0, 0 });
    try std.testing.expectEqual(@as(?test_memory.Spot, null), code.spot);
    try std.testing.expect(code.same_hash);
    const copy = try test_compare(flash_copy, &.{ 7, 7, 7, 7 }, &.{ 8, 8, 8, 8 }, .{ 0, 0 }, .{ 7, 8 });
    try std.testing.expectEqual(@as(?test_memory.Spot, null), copy.spot);
    try std.testing.expect(copy.same_hash);
}

test "a different initial value of a variable in RAM is a difference" {
    const out = try test_compare(ram_base, &.{ 5, 0, 0, 0 }, &.{ 6, 0, 0, 0 }, .{ 0, 0 }, .{ 5, 6 });
    try std.testing.expectEqual(test_memory.Spot{ .address = ram_base, .expected = 5, .actual = 6 }, out.spot.?);
    try std.testing.expect(!out.same_hash);
}

test "an initialiser that both runs wrote the same value over is not a difference" {
    const out = try test_compare(ram_base, &.{ 9, 0, 0, 0 }, &.{ 9, 0, 0, 0 }, .{ 0, 0 }, .{ 5, 6 });
    try std.testing.expectEqual(@as(?test_memory.Spot, null), out.spot);
    try std.testing.expect(out.same_hash);
}

test "two writes that only look alike against their own loads are a difference" {
    const out = try test_compare(ram_base, &.{ 9, 0, 0, 0 }, &.{ 10, 0, 0, 0 }, .{ 0, 0 }, .{ 5, 6 });
    try std.testing.expectEqual(test_memory.Spot{ .address = ram_base, .expected = 9, .actual = 10 }, out.spot.?);
    try std.testing.expect(!out.same_hash);
}

test "post-load guest writes to read-only code or load-copy bytes diverge with exact Spot" {
    // Rebuilt run mutates byte +2 of its RAM-resident read-only code segment from 2 to 0x99.
    const ro_write = try test_compare(rom_base, &.{ 1, 1, 1, 1 }, &.{ 2, 2, 0x99, 2 }, .{ 1, 2 }, .{ 0, 0 });
    try std.testing.expectEqual(
        test_memory.Spot{ .address = rom_base + 2, .expected = 1, .actual = 0x99 },
        ro_write.spot.?,
    );
    try std.testing.expect(!ro_write.same_hash);

    // Rebuilt run mutates byte +1 of its load-copy source from 8 to 0x55.
    const lma_write = try test_compare(flash_copy, &.{ 7, 7, 7, 7 }, &.{ 8, 0x55, 8, 8 }, .{ 0, 0 }, .{ 7, 8 });
    try std.testing.expectEqual(
        test_memory.Spot{ .address = flash_copy + 1, .expected = 7, .actual = 0x55 },
        lma_write.spot.?,
    );
    try std.testing.expect(!lma_write.same_hash);
}

test "zero-wiping a read-only page post-load diverges instead of skipping as clean" {
    var images: Sides = .{};
    defer images.deinit();
    try test_image(&images.original, 0x42, 0);
    try test_image(&images.rebuilt, 0x42, 0);
    const mask: test_memory.Mask = .{
        .a = try test_elf.Image.init(images.original.items),
        .b = try test_elf.Image.init(images.rebuilt.items),
    };

    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    try test_section(&a, rom_base, &.{ 0x42, 0x42, 0x42, 0x42 });
    // Rebuilt run zero-wiped the entire 4 KiB page so the save stream omitted the zero page.
    try emptyRegionSection(&b, rom_base);

    const out = try compareRawSections(a.items, b.items, mask);
    try std.testing.expectEqual(test_memory.Spot{ .address = rom_base, .expected = 0x42, .actual = 0 }, out.spot.?);
    try std.testing.expect(!out.same_hash);
}

test "extra unmutated read-only ITCM window in rebuilt ELF hashes and compares compatible" {
    var images: Sides = .{};
    defer images.deinit();
    try singleSegImage(&images.original, 0x1000, 0x1000, 8, 8, 5, 0x11);
    // Rebuilt ELF grew into a second dynamic ITCM page at 0x2000.
    var head = std.mem.zeroes(test_elf.Header);
    head.magic = "\x7fELF".*;
    head.class = 1;
    head.data = 1;
    head.e_machine = test_elf.em_arm;
    head.e_phoff = @sizeOf(test_elf.Header);
    head.e_phentsize = @sizeOf(test_elf.ProgramHeader);
    head.e_phnum = 2;
    const body = @sizeOf(test_elf.Header) + 2 * @sizeOf(test_elf.ProgramHeader);
    const loads = [_]test_elf.ProgramHeader{
        .{
            .p_type = test_elf.pt_load,
            .p_offset = body,
            .p_vaddr = 0x1000,
            .p_paddr = 0x1000,
            .p_filesz = 8,
            .p_memsz = 8,
            .p_flags = 5,
            .p_align = 4,
        },
        .{
            .p_type = test_elf.pt_load,
            .p_offset = body + 8,
            .p_vaddr = 0x2000,
            .p_paddr = 0x2000,
            .p_filesz = 8,
            .p_memsz = 8,
            .p_flags = 5,
            .p_align = 4,
        },
    };
    try images.rebuilt.appendSlice(gpa, std.mem.asBytes(&head));
    for (loads) |load| {
        try images.rebuilt.appendSlice(gpa, std.mem.asBytes(&load));
    }
    try images.rebuilt.appendNTimes(gpa, 0x22, 16);

    const mask: test_memory.Mask = .{
        .a = try test_elf.Image.init(images.original.items),
        .b = try test_elf.Image.init(images.rebuilt.items),
    };
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    try test_section(&a, 0x1000, &@as([8]u8, @splat(0x11)));

    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    // Two dynamic extra regions in rebuilt save stream (0x1000 and 0x2000).
    try b.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, 2)));
    for ([_]u32{ 0x1000, test_memory.page, 1, 0 }) |w| {
        try b.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, w)));
    }
    var p1: [test_memory.page]u8 = @splat(0);
    @memset(p1[0..8], 0x22);
    try b.appendSlice(gpa, &p1);
    for ([_]u32{ 0x2000, test_memory.page, 1, 0 }) |w| {
        try b.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, w)));
    }
    try b.appendSlice(gpa, &p1);

    const clean = try compareRawSections(a.items, b.items, mask);
    try std.testing.expectEqual(@as(?test_memory.Spot, null), clean.spot);
    try std.testing.expect(clean.same_hash);

    // Mutate one byte inside the rebuilt extra page at 0x2003 -> must diverge!
    b.items[b.items.len - test_memory.page + 3] = 0x77;
    const dirty = try compareRawSections(a.items, b.items, mask);
    try std.testing.expectEqual(test_memory.Spot{ .address = 0x2003, .expected = 0, .actual = 0x77 }, dirty.spot.?);
    try std.testing.expect(!dirty.same_hash);
}

test "Non-Secure alias RO segment normalizes to canonical SRAM and catches post-load writes" {
    var images: Sides = .{};
    defer images.deinit();
    try singleSegImage(&images.original, test_memmap.ns_sram_base, test_memmap.ns_sram_base, 4, 4, 4, 0xAA);
    try singleSegImage(&images.rebuilt, test_memmap.ns_sram_base, test_memmap.ns_sram_base, 4, 4, 4, 0xBB);
    const mask: test_memory.Mask = .{
        .a = try test_elf.Image.init(images.original.items),
        .b = try test_elf.Image.init(images.rebuilt.items),
    };

    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    try test_section(&a, test_memmap.sram_base, &.{ 0xAA, 0xAA, 0xAA, 0xAA });
    try test_section(&b, test_memmap.sram_base, &.{ 0xBB, 0xBB, 0xBB, 0xBB });
    const ok = try compareRawSections(a.items, b.items, mask);
    try std.testing.expectEqual(@as(?test_memory.Spot, null), ok.spot);
    try std.testing.expect(ok.same_hash);

    b.items[b.items.len - test_memory.page + 1] = 0xCC;
    const bad = try compareRawSections(a.items, b.items, mask);
    try std.testing.expectEqual(
        test_memory.Spot{ .address = test_memmap.sram_base + 1, .expected = 0xAA, .actual = 0xCC },
        bad.spot.?,
    );
    try std.testing.expect(!bad.same_hash);
}

test "RO in original overlapping writable .bss in rebuilt compares raw" {
    var images: Sides = .{};
    defer images.deinit();
    try singleSegImage(&images.original, test_memmap.sram_base, test_memmap.sram_base, 4, 4, 4, 0x33);
    // Rebuilt places a zero-initialized writable .bss (filesz = 0, memsz = 4, flags = RW) at sram_base.
    try singleSegImage(&images.rebuilt, test_memmap.sram_base, test_memmap.sram_base, 0, 4, 6, 0);
    const mask: test_memory.Mask = .{
        .a = try test_elf.Image.init(images.original.items),
        .b = try test_elf.Image.init(images.rebuilt.items),
    };

    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    try test_section(&a, test_memmap.sram_base, &.{ 0x33, 0x33, 0x33, 0x33 });
    try test_section(&b, test_memmap.sram_base, &.{ 0, 0, 0, 0 });
    const out = try compareRawSections(a.items, b.items, mask);
    try std.testing.expectEqual(
        test_memory.Spot{ .address = test_memmap.sram_base, .expected = 0x33, .actual = 0 },
        out.spot.?,
    );
    try std.testing.expect(!out.same_hash);
}

const test_self = @This();

const test_memory = test_self;
const test_memmap = test_ra8_chip.core.memmap;
const test_elf = test_ra8_board.image.elf;

const gpa = std.testing.allocator;

const rom_base: u32 = 0x1000;
const flash_copy: u32 = 0x1100;
const ram_base: u32 = 0x2000_0000;

/// A one-region section: the page at offset 0 holds `bytes`, the rest of
/// the 4 KiB region is left out.
fn test_section(out: *std.ArrayList(u8), base: u32, bytes: []const u8) !void {
    for ([_]u32{ 1, base, test_memory.page, 1, 0 }) |word| {
        try out.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, word)));
    }
    var page_buf: [test_memory.page]u8 = @splat(0);
    @memcpy(page_buf[0..bytes.len], bytes);
    try out.appendSlice(gpa, &page_buf);
}

fn emptyRegionSection(out: *std.ArrayList(u8), base: u32) !void {
    for ([_]u32{ 1, base, test_memory.page, 0 }) |word| {
        try out.appendSlice(gpa, std.mem.asBytes(&std.mem.nativeToLittle(u32, word)));
    }
}

/// An ELF with a read-only code segment at `rom_base` and an initialised
/// data segment that runs in RAM and is loaded at `flash_copy`.
fn test_image(out: *std.ArrayList(u8), code: u8, data: u8) !void {
    var head = std.mem.zeroes(test_elf.Header);
    head.magic = "\x7fELF".*;
    head.class = 1;
    head.data = 1;
    head.e_machine = test_elf.em_arm;
    head.e_phoff = @sizeOf(test_elf.Header);
    head.e_phentsize = @sizeOf(test_elf.ProgramHeader);
    head.e_phnum = 2;
    const body = @sizeOf(test_elf.Header) + 2 * @sizeOf(test_elf.ProgramHeader);
    const loads = [_]test_elf.ProgramHeader{
        .{
            .p_type = test_elf.pt_load,
            .p_offset = body,
            .p_vaddr = rom_base,
            .p_paddr = rom_base,
            .p_filesz = 4,
            .p_memsz = 4,
            .p_flags = 5,
            .p_align = 4,
        },
        .{
            .p_type = test_elf.pt_load,
            .p_offset = body + 4,
            .p_vaddr = ram_base,
            .p_paddr = flash_copy,
            .p_filesz = 4,
            .p_memsz = 4,
            .p_flags = 6,
            .p_align = 4,
        },
    };
    try out.appendSlice(gpa, std.mem.asBytes(&head));
    for (loads) |load| {
        try out.appendSlice(gpa, std.mem.asBytes(&load));
    }
    try out.appendSlice(gpa, &[_]u8{ code, code, code, code, data, data, data, data });
}

fn singleSegImage(
    out: *std.ArrayList(u8),
    vaddr: u32,
    paddr: u32,
    filesz: u32,
    memsz: u32,
    flags: u32,
    fill: u8,
) !void {
    var head = std.mem.zeroes(test_elf.Header);
    head.magic = "\x7fELF".*;
    head.class = 1;
    head.data = 1;
    head.e_machine = test_elf.em_arm;
    head.e_phoff = @sizeOf(test_elf.Header);
    head.e_phentsize = @sizeOf(test_elf.ProgramHeader);
    head.e_phnum = 1;
    const body = @sizeOf(test_elf.Header) + @sizeOf(test_elf.ProgramHeader);
    const load = test_elf.ProgramHeader{
        .p_type = test_elf.pt_load,
        .p_offset = body,
        .p_vaddr = vaddr,
        .p_paddr = paddr,
        .p_filesz = filesz,
        .p_memsz = memsz,
        .p_flags = flags,
        .p_align = 4,
    };
    try out.appendSlice(gpa, std.mem.asBytes(&head));
    try out.appendSlice(gpa, std.mem.asBytes(&load));
    try out.appendNTimes(gpa, fill, filesz);
}

const Sides = struct {
    original: std.ArrayList(u8) = .empty,
    rebuilt: std.ArrayList(u8) = .empty,

    fn deinit(self: *Sides) void {
        self.original.deinit(gpa);
        self.rebuilt.deinit(gpa);
    }
};

const Compare = struct { spot: ?test_memory.Spot, same_hash: bool };

fn compareRawSections(a_bytes: []const u8, b_bytes: []const u8, mask: test_memory.Mask) !Compare {
    const parsed_a = try test_memory.parse(a_bytes);
    const parsed_b = try test_memory.parse(b_bytes);
    var ha = std.crypto.hash.Blake3.init(.{});
    var hb = std.crypto.hash.Blake3.init(.{});
    test_memory.hash(&ha, parsed_a, mask);
    test_memory.hash(&hb, parsed_b, mask.flipped());
    var da: [16]u8 = undefined;
    var db: [16]u8 = undefined;
    ha.final(&da);
    hb.final(&db);
    return .{ .spot = test_memory.firstDifference(parsed_a, parsed_b, mask), .same_hash = std.mem.eql(u8, &da, &db) };
}

/// The first difference between two runs' memory, and whether they hash
/// alike, with each run's image built from its code and initial data bytes.
fn test_compare(base: u32, left: []const u8, right: []const u8, code: [2]u8, data: [2]u8) !Compare {
    var images: Sides = .{};
    defer images.deinit();
    try test_image(&images.original, code[0], data[0]);
    try test_image(&images.rebuilt, code[1], data[1]);
    const mask: test_memory.Mask = .{
        .a = try test_elf.Image.init(images.original.items),
        .b = try test_elf.Image.init(images.rebuilt.items),
    };
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    try test_section(&a, base, left);
    try test_section(&b, base, right);
    return compareRawSections(a.items, b.items, mask);
}
