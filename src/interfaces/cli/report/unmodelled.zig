//! The unmodelled-register worklist in the end-of-run report: the lowest
//! peripheral addresses the firmware touched that no block models. The
//! summary line counts them; this names them, so the next model to write is
//! one run away instead of one bisection away.
const std = @import("std");

const ra8_chip = @import("ra8_chip");
const registry = @import("ra8_chip").periph.registry;

/// Enough to name the next model without burying the rest of the report.
pub const limit: usize = 16;

pub const Entry = struct {
    address: u32,
    written: bool,
};

/// Fill `out` with the lowest unmodelled addresses, ascending, and return the
/// filled prefix.
pub fn lowest(bus: *const registry.Bus, out: []Entry) []Entry {
    var count: usize = 0;
    var cells = bus.cells.iterator();
    while (cells.next()) |cell| {
        const entry: Entry = .{ .address = cell.key_ptr.*, .written = cell.value_ptr.written };
        count = insert(out, count, entry);
    }
    return out[0..count];
}

/// Insert into the sorted prefix `out[0..count]`, dropping the highest entry
/// once `out` is full. Returns the new prefix length.
fn insert(out: []Entry, count: usize, entry: Entry) usize {
    var at: usize = count;
    while (at > 0 and out[at - 1].address > entry.address) : (at -= 1) {}
    if (at >= out.len) return count;
    const kept = @min(count + 1, out.len);
    var slot: usize = kept - 1;
    while (slot > at) : (slot -= 1) {
        out[slot] = out[slot - 1];
    }
    out[at] = entry;
    return kept;
}

/// One line per listed address, then how many were left off.
pub fn section(bus: *const registry.Bus, out: anytype) !void {
    if (bus.unmodelled_faults != 0) {
        const last = bus.last_unmodelled_fault orelse 0;
        try out.print("unmodelled MMIO faults: {d} refused (last: 0x{X:0>8})\n", .{ bus.unmodelled_faults, last });
    }
    var buffer: [limit]Entry = undefined;
    const shown = lowest(bus, &buffer);
    for (shown) |entry| {
        const how = if (entry.written) "written" else "read only";
        try out.print("unmodelled: 0x{X:0>8} {s}\n", .{ entry.address, how });
    }
    const total = bus.unmodelledAddresses();
    if (total > shown.len) try out.print("unmodelled: {d} more not listed\n", .{total - shown.len});
}

const Bus = ra8_chip.periph.registry.Bus;

test "lists unmodelled addresses lowest first with how they were touched" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.write(0x4000_0200, 4, 1);
    _ = bus.read(0x4000_0100, 4);
    bus.write(0x5000_0300, 2, 7);
    var buffer: [limit]Entry = undefined;
    const shown = lowest(&bus, &buffer);
    try std.testing.expectEqual(@as(usize, 3), shown.len);
    try std.testing.expectEqual(@as(u32, 0x4000_0100), shown[0].address);
    try std.testing.expect(!shown[0].written);
    try std.testing.expectEqual(@as(u32, 0x4000_0200), shown[1].address);
    try std.testing.expect(shown[1].written);
    try std.testing.expectEqual(@as(u32, 0x4000_0300), shown[2].address);
}

test "keeps only the lowest addresses once the buffer is full" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();
    var address: u32 = 0x4000_0040;
    while (address > 0x4000_0000) : (address -= 4) {
        bus.write(address, 4, 0);
    }
    var buffer: [3]Entry = undefined;
    const shown = lowest(&bus, &buffer);
    try std.testing.expectEqual(@as(usize, 3), shown.len);
    try std.testing.expectEqual(@as(u32, 0x4000_0004), shown[0].address);
    try std.testing.expectEqual(@as(u32, 0x4000_0008), shown[1].address);
    try std.testing.expectEqual(@as(u32, 0x4000_000C), shown[2].address);
}

test "the section names each address and counts the rest" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();
    var index: u32 = 0;
    while (index < limit + 2) : (index += 1) {
        bus.write(0x4000_1000 + index * 4, 4, 0);
    }
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try section(&bus, &text.writer);
    try std.testing.expect(std.mem.startsWith(u8, text.written(), "unmodelled: 0x40001000 written\n"));
    try std.testing.expect(std.mem.endsWith(u8, text.written(), "unmodelled: 2 more not listed\n"));
}

test "an empty bus reports nothing" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try section(&bus, &text.writer);
    try std.testing.expectEqual(@as(usize, 0), text.written().len);
}
