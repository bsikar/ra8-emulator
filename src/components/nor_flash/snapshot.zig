//! The OSPI NOR flash's half of the `storage` snapshot section (RA8EMU-674,
//! RA8EMU-1104): the part's capacity, then the sectors something wrote as
//! sparse entries (snapshot/sparse.zig), 4 KiB each, by ascending number.
//!
//! The capacity is the board profile's, not state: a file saved for another
//! capacity is refused. A load is two steps, so the board's section can read
//! every half before it changes anything: `read` gives a `Staged` part, and
//! `install` puts the flash built from it in place.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const flash = @import("flash.zig");
const sparse = @import("ra8_snapshot").sparse;

const Flash = flash.Flash;

const sector_len = flash.part.sector_len;
const Sectors = sparse.List(sector_len);
/// The largest part the format takes, in bytes.
const max_capacity: u32 = 256 * 1024 * 1024;

pub fn write(writer: anytype, part: *const Flash) !void {
    try fields.write(writer, part.capacity);
    try fields.write(writer, part.live());
    var sector: [sector_len]u8 = undefined;
    for (0..part.capacity / sector_len) |index| {
        if (!part.sectorDirty(@intCast(index))) continue;
        try fields.write(writer, @as(u32, @intCast(index)));
        part.readSector(@intCast(index), &sector);
        try writer.writeAll(&sector);
    }
}

/// A part read from a payload and not yet built.
pub const Staged = struct {
    capacity: u32,
    sectors: Sectors,

    /// Whether the file was saved for `live`'s capacity and every sector
    /// lands inside it.
    pub fn fits(self: *const Staged, live: *const Flash) bool {
        if (self.capacity != live.capacity) return false;
        var i: u32 = 0;
        while (i < self.sectors.count) : (i += 1) {
            if (self.sectors.number(i) >= live.capacity / sector_len) return false;
        }
        return true;
    }

    /// A fresh flash of `live`'s capacity holding these sectors, on `live`'s
    /// allocator. On failure nothing is left allocated.
    pub fn build(self: *const Staged, live: *const Flash) !Flash {
        var built = Flash.initWithJedec(live.allocator, live.jedec_prefix[0], live.jedec_prefix[1]);
        errdefer built.deinit();
        built.capacity = live.capacity;
        if (self.sectors.count > 0) {
            try built.resize(built.capacity);
            var i: u32 = 0;
            while (i < self.sectors.count) : (i += 1) {
                try built.loadSector(
                    self.sectors.number(i),
                    self.sectors.value(i),
                );
            }
        } else if (built.capacity > 0) {
            const sectors = built.capacity / sector_len;
            const bits = try built.allocator.alloc(u8, (sectors + 7) / 8);
            @memset(bits, 0);
            built.dirty = bits;
        }
        return built;
    }
};

pub fn read(cursor: *fields.Cursor) fields.Error!Staged {
    const capacity = try fields.read(u32, cursor);
    return .{ .capacity = capacity, .sectors = try Sectors.read(cursor, inMaximumPart) };
}

/// Put `built` in `live`'s place and free what `live` held.
pub fn install(live: *Flash, built: Flash) void {
    if (live.obs) |o| o.barrier(.{ .component = .{ .owner = live, .what = .install } });
    const obs = live.obs;
    const reuse_backing = built.inverted.len == 0 and built.capacity != 0 and
        live.capacity == built.capacity and live.inverted.len == built.capacity;
    if (reuse_backing) {
        live.clearDirtySectors();
        if (live.dirty.len != 0) live.allocator.free(live.dirty);
        live.dirty = built.dirty;
        live.allocator = built.allocator;
        live.obs = obs;
        return;
    }
    live.deinit();
    live.* = built;
    live.obs = obs;
}

fn inMaximumPart(number: u32) bool {
    return number < max_capacity / sector_len;
}

fn busy() !flash.Flash {
    var part = flash.Flash.init(std.testing.allocator);
    errdefer part.deinit();
    try part.program(0x2000, 0x0F);
    try part.program(0x10_0004, 0xA5);
    return part;
}

fn written(part: *const flash.Flash, out: *std.Io.Writer.Allocating) !void {
    try write(&out.writer, part);
}

test "the part reads back into a fresh one with its sectors" {
    var part = try busy();
    defer part.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try written(&part, &out);
    // Capacity, the sector count, then two sectors of a number and 4 KiB.
    try std.testing.expectEqual(@as(usize, 4 + 4 + 2 * (4 + 0x1000)), out.written().len);
    try std.testing.expectEqual(part.capacity, std.mem.readInt(u32, out.written()[0..4], .little));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, out.written()[4..8], .little));

    var fresh = flash.Flash.init(std.testing.allocator);
    defer fresh.deinit();
    try fresh.program(0x9000, 0x11);
    var cursor: fields.Cursor = .{ .bytes = out.written() };
    const staged = try read(&cursor);
    try std.testing.expect(cursor.done());
    try std.testing.expect(staged.fits(&fresh));
    try std.testing.expectEqual(@as(u32, 1), fresh.live());

    install(&fresh, try staged.build(&fresh));
    try std.testing.expectEqual(@as(u32, 2), fresh.live());
    try std.testing.expectEqual(@as(u8, 0x0F), fresh.byte(0x2000));
    try std.testing.expectEqual(@as(u8, 0xA5), fresh.byte(0x10_0004));
    try std.testing.expectEqual(flash.Flash.init(std.testing.allocator).byte(0x9000), fresh.byte(0x9000));
    var again = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer again.deinit();
    try written(&fresh, &again);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}

test "a file saved for another capacity does not fit" {
    var part = try busy();
    defer part.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try written(&part, &out);
    var smaller = flash.Flash.init(std.testing.allocator);
    defer smaller.deinit();
    try smaller.resize(32 * 1024 * 1024);
    var cursor: fields.Cursor = .{ .bytes = out.written() };
    const staged = try read(&cursor);
    try std.testing.expect(!staged.fits(&smaller));
    try std.testing.expect(staged.fits(&part));
}

test "a sector past this part does not fit, and one past any part is refused" {
    var part = try busy();
    defer part.deinit();
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try written(&part, &out);
    const bytes = out.written();
    // The last sector entry's number sits 4 KiB + 4 bytes from the end.
    const at = bytes.len - 4 - 0x1000;
    std.mem.writeInt(u32, bytes[at..][0..4], 0xFFFF, .little);
    var cursor: fields.Cursor = .{ .bytes = bytes };
    const staged = try read(&cursor);
    try std.testing.expect(!staged.fits(&part));
    std.mem.writeInt(u32, bytes[at..][0..4], 0x1_0000, .little);
    cursor = .{ .bytes = bytes };
    try std.testing.expectError(error.BadValue, read(&cursor));
}

test "install updates capacity even when both live and built have unallocated backing" {
    var live = flash.Flash.init(std.testing.allocator);
    defer live.deinit();
    var empty = flash.Flash.init(std.testing.allocator);
    empty.capacity = 0;
    install(&live, empty);
    try std.testing.expectEqual(@as(u32, 0), live.capacity);
}
