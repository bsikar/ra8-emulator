//! The pages an image asks to have mapped.
//!
//! A PT_LOAD segment lands wherever the linker put it, and the memory behind
//! it is mapped a page at a time. Two segments of one image routinely share a
//! page: a small app's .text and its .data sit a few hundred bytes apart in
//! MRAM, so the page holding the end of one also holds the start of the next.
//! Asking the CPU model to map a page it already holds is refused outright,
//! which ends the load before the image is on the part at all, so every
//! segment's pages are collected and merged here and only whole, disjoint
//! ranges are handed over to be mapped.
const std = @import("std");

const elf = @import("elf.zig");
const loaded_image = @import("ra8_chip").core.loaded_image;

/// Bytes in a page. The CPU model maps at this granularity, so a range that
/// is not a whole number of these cannot be asked for.
const page_bytes: u32 = 0x1000;

/// How many disjoint ranges one image may ask for. A firmware image has a
/// handful of load segments (text, data, the option-setting and OTP windows),
/// and merging brings them below that again.
const capacity: usize = 16;

pub const Error = error{TooManyRanges};

/// A whole number of pages, from `base` up to but not including `end`.
/// `end` is 64-bit so a range reaching the top of the address space is still
/// expressible; `base` is where a map starts and stays 32-bit.
pub const Range = loaded_image.Range;

/// The merged set of page ranges an image needs.
pub const Set = struct {
    ranges: [capacity]Range = undefined,
    count: usize = 0,

    /// Claim the pages holding `span` bytes from `address`, absorbing every
    /// range already claimed that overlaps or abuts them. A zero-length
    /// segment still claims the page it sits on: the CPU model has to hold
    /// that page before anything can be written there.
    pub fn add(self: *Set, address: u32, span: u64) Error!void {
        var low: u64 = address & ~@as(u32, page_bytes - 1);
        var high: u64 = roundUp(@as(u64, address) +| @max(span, 1));
        var kept: usize = 0;
        for (self.ranges[0..self.count]) |range| {
            if (range.end < low or @as(u64, range.base) > high) {
                self.ranges[kept] = range;
                kept += 1;
                continue;
            }
            low = @min(low, @as(u64, range.base));
            high = @max(high, range.end);
        }
        if (kept == capacity) return Error.TooManyRanges;
        self.ranges[kept] = .{ .base = @intCast(low), .end = high };
        self.count = kept + 1;
        std.mem.sort(Range, self.ranges[0..self.count], {}, lowerBase);
    }

    /// The ranges claimed, in address order.
    pub fn items(self: *const Set) []const Range {
        return self.ranges[0..self.count];
    }
};

/// Every page an image's load segments need, merged.
pub fn forImage(image: elf.Image) Error!Set {
    var set = Set{};
    var index: u16 = 0;
    while (index < image.segmentCount()) : (index += 1) {
        const segment = image.loadSegment(index) orelse continue;
        try set.add(segment.paddr, loadSpan(segment));
    }
    return set;
}

/// The bytes a segment needs mapped at its load address.
///
/// A segment that runs where it loads claims the larger of what it carries
/// and what it reserves: .bss is a load segment with no bytes in the file and
/// a memory size, and the page holding it still has to be mapped for the
/// firmware to zero it. A segment that runs somewhere else, .data copied out
/// of MRAM into SRAM at boot, leaves only its file bytes at the load address;
/// its .bss belongs to the run address, so claiming it there would ask for
/// MRAM past the end of the part (RA8EMU-400).
fn loadSpan(segment: elf.Segment) u64 {
    if (segment.paddr != segment.vaddr) return segment.bytes.len;
    return @max(segment.memsz, segment.bytes.len);
}

fn roundUp(address: u64) u64 {
    const mask = ~@as(u64, page_bytes - 1);
    if (address >= mask) return mask;
    return (address + page_bytes - 1) & mask;
}

fn lowerBase(_: void, left: Range, right: Range) bool {
    return left.base < right.base;
}

test "a segment claims the pages it lands on, not the bytes" {
    var set = Set{};
    try set.add(0x0200_0040, 0x10);
    try std.testing.expectEqual(@as(usize, 1), set.items().len);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), set.items()[0].base);
    try std.testing.expectEqual(@as(u64, 0x0200_1000), set.items()[0].end);
    try std.testing.expectEqual(page_bytes, set.items()[0].size());
}

test "a segment that spans a page boundary claims both pages" {
    var set = Set{};
    try set.add(0x0200_0FF0, 0x20);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), set.items()[0].base);
    try std.testing.expectEqual(@as(u64, 0x0200_2000), set.items()[0].end);
}

test "two segments sharing a page are one range, which is what a real image does" {
    // blink.elf: .text at 0x02000000 for 0x1F72, then .data at 0x02001F74.
    // Mapped separately the second asks for a page the first already holds.
    var set = Set{};
    try set.add(0x0200_0000, 0x1F72);
    try set.add(0x0200_1F74, 0x8D8);
    try std.testing.expectEqual(@as(usize, 1), set.items().len);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), set.items()[0].base);
    try std.testing.expectEqual(@as(u64, 0x0200_3000), set.items()[0].end);
}

test "ranges that only touch are joined, so no page is mapped twice" {
    var set = Set{};
    try set.add(0x0200_0000, 0x1000);
    try set.add(0x0200_1000, 0x1000);
    try std.testing.expectEqual(@as(usize, 1), set.items().len);
    try std.testing.expectEqual(@as(u64, 0x0200_2000), set.items()[0].end);
}

test "ranges a page apart stay apart" {
    var set = Set{};
    try set.add(0x0200_0000, 0x1000);
    try set.add(0x0200_2000, 0x1000);
    try std.testing.expectEqual(@as(usize, 2), set.items().len);
}

test "a claim bridging two ranges absorbs them both" {
    var set = Set{};
    try set.add(0x0200_0000, 0x1000);
    try set.add(0x0200_4000, 0x1000);
    try std.testing.expectEqual(@as(usize, 2), set.items().len);
    try set.add(0x0200_1000, 0x3000);
    try std.testing.expectEqual(@as(usize, 1), set.items().len);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), set.items()[0].base);
    try std.testing.expectEqual(@as(u64, 0x0200_5000), set.items()[0].end);
}

test "ranges come back in address order however they were claimed" {
    var set = Set{};
    try set.add(0x2E17_700, 0x224);
    try set.add(0x0200_0000, 0x10);
    try set.add(0x02C9_F040, 0x5C4);
    var previous: u32 = 0;
    for (set.items()) |range| {
        try std.testing.expect(range.base >= previous);
        previous = range.base;
    }
    try std.testing.expectEqual(@as(usize, 3), set.items().len);
}

test "a segment that reserves but carries nothing still claims its page" {
    var set = Set{};
    try set.add(0x2200_08D8, 0);
    try std.testing.expectEqual(@as(usize, 1), set.items().len);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), set.items()[0].base);
}

test "more disjoint ranges than the set holds is refused, not truncated" {
    var set = Set{};
    for (0..capacity) |index| {
        try set.add(@intCast(index * 0x2000), 0x10);
    }
    try std.testing.expectEqual(capacity, set.items().len);
    try std.testing.expectError(error.TooManyRanges, set.add(0x1000_0000, 0x10));
}

test "a claim that merges is not refused once the set is full" {
    var set = Set{};
    for (0..capacity) |index| {
        try set.add(@intCast(index * 0x2000), 0x10);
    }
    try set.add(0x0000_0800, 0x10);
    try std.testing.expectEqual(capacity, set.items().len);
}

test "a segment that runs where it loads claims its .bss too" {
    const bytes = @as([8]u8, @splat(0));
    const here = elf.Segment{
        .vaddr = 0x2200_0000,
        .paddr = 0x2200_0000,
        .flags = 6,
        .bytes = &bytes,
        .memsz = 0x400,
    };
    try std.testing.expectEqual(@as(u64, 0x400), loadSpan(here));
}

test "data copied out of MRAM claims only its file bytes at the load address" {
    const bytes = @as([0xD8]u8, @splat(0));
    // pagecache's .data: loads at the end of its text, runs in SRAM with
    // nearly 1 MiB of .bss that would run past the end of MRAM.
    const copied = elf.Segment{
        .vaddr = 0x2200_0000,
        .paddr = 0x0202_65B8,
        .flags = 6,
        .bytes = &bytes,
        .memsz = 0xF_7B24,
    };
    try std.testing.expectEqual(@as(u64, 0xD8), loadSpan(copied));
}
