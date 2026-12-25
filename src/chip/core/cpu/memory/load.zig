//! An ELF image streamed into guest memory (RA8EMU-539, RA8EMU-1343).
//!
//! Pages outside the machine's declared regions and option window are mapped
//! only when the machine's `MemoryMap` allows extra pages; otherwise an
//! out-of-range load segment is refused with `Error.MapFailed`. Segment bytes
//! land through `Guest.program` so read-only flash regions can be populated at
//! load time while guest stores to flash fault at run time.
const std = @import("std");

const Guest = @import("guest/guest.zig").Guest;
const loaded_image = @import("../../loaded_image.zig");
const option_window = @import("../../../periph/mram/window.zig");
const Store = @import("store.zig").Store;

pub const Error = error{ MapFailed, WriteFailed };

const page_bytes: u32 = 0x1000;

pub fn image(memory: Guest, loaded: loaded_image.Image) Error!u32 {
    try mapRanges(memory, loaded.maps);
    var written: u32 = 0;
    for (loaded.segments) |segment| {
        if (memory.allowsExtraPages() and option_window.overlapsExtraMram(segment.paddr, segment.bytes.len)) {
            option_window.programSegment(memory, segment.paddr, segment.bytes) catch return Error.WriteFailed;
        } else {
            memory.program(segment.paddr, segment.bytes) catch return Error.WriteFailed;
        }
        const seg_len = std.math.cast(u32, segment.bytes.len) orelse return Error.WriteFailed;
        written = std.math.add(u32, written, seg_len) catch return Error.WriteFailed;
    }
    if (written == 0) return Error.WriteFailed;
    return written;
}

fn validSize(range: loaded_image.Range) Error!u32 {
    const limit: u64 = @as(u64, 1) << 32;
    if (range.end < range.base or range.end > limit) return Error.MapFailed;
    return std.math.cast(u32, range.end - range.base) orelse return Error.MapFailed;
}

fn mapRanges(memory: Guest, ranges: []const loaded_image.Range) Error!void {
    for (ranges) |range| {
        const size = try validSize(range);
        if (size == 0) continue;
        if (memory.backed(range.base, size)) continue;
        if (memory.allowsExtraPages()) {
            const claimed = option_window.claim(memory, range.base, size) catch return Error.MapFailed;
            if (claimed) continue;
        }
        if (!memory.allowsExtraPages()) return Error.MapFailed;
        try mapPages(memory, range);
    }
}

fn mapPages(memory: Guest, range: loaded_image.Range) Error!void {
    var at: u64 = range.base;
    const end: u64 = range.end;
    while (at < end) : (at += page_bytes) {
        if (memory.backed(@intCast(at), page_bytes)) continue;
        if (option_window.overlapsExtraMram(@intCast(at), page_bytes)) {
            _ = option_window.claim(memory, @intCast(at), page_bytes) catch return Error.MapFailed;
            continue;
        }
        memory.map(@intCast(at), page_bytes) catch return Error.MapFailed;
    }
}

test "mapRanges maps a top-of-4GiB page without u32 overflow and rejects out-of-range ends" {
    var store = try Store.init(null);
    defer store.deinit();
    const guest: Guest = .{ .store = &store };
    const top = [_]loaded_image.Range{.{ .base = 0xFFFF_F000, .end = 0x1_0000_0000 }};
    try mapRanges(guest, &top);
    try std.testing.expect(guest.backed(0xFFFF_F000, page_bytes));

    const past = [_]loaded_image.Range{.{ .base = 0xFFFF_F000, .end = 0x1_0000_1000 }};
    try std.testing.expectError(Error.MapFailed, mapRanges(guest, &past));

    const inverted = [_]loaded_image.Range{.{ .base = 0x2000_1000, .end = 0x2000_0000 }};
    try std.testing.expectError(Error.MapFailed, mapRanges(guest, &inverted));
}
