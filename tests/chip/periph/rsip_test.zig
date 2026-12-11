//! Tests for src/chip/periph/rsip.zig: bounded reserved RSIP-E50D aperture.
const std = @import("std");
const ra8 = @import("ra8");

const periph = ra8.chip.periph.registry;
const periph_list = ra8.session.periph_list;
const rsip = ra8.chip.periph.rsip;

test "RSIP aperture geometry matches 0x403B0000..0x403B0FFF with no synthetic register map" {
    try std.testing.expectEqual(@as(u32, 0x403B_0000), rsip.win_base);
    try std.testing.expectEqual(@as(u32, 0x1000), rsip.win_span);
    const blk = rsip.block();
    try std.testing.expectEqualStrings("RSIP", blk.name);
    try std.testing.expectEqual(rsip.win_base, blk.base);
    try std.testing.expectEqual(rsip.win_span, blk.size);
    try std.testing.expect(blk.repeatFn == null);
    try std.testing.expect(periph_list.registers("RSIP") == null);
}

test "RSIP reads return zero across repeated polls without alternating or sticking" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(rsip.block());

    const offsets = [_]u32{ 0x000, 0x004, 0x008, 0x010, 0x080, 0x100, 0x800, 0xFFC };
    const widths = [_]u3{ 1, 2, 4 };
    for (offsets) |offset| {
        const secure_addr = rsip.win_base + offset;
        const ns_addr = secure_addr + periph.ns_offset;
        for (widths) |w| {
            // Repeated reads must stay zero and never alternate to all-ones.
            for (0..4) |_| {
                try std.testing.expectEqual(@as(u32, 0), bus.read(secure_addr, w));
                try std.testing.expectEqual(@as(u32, 0), bus.read(ns_addr, w));
                try std.testing.expectEqual(@as(?u32, 0), bus.peek(secure_addr, w));
                try std.testing.expectEqual(@as(?u32, 0), bus.peek(ns_addr, w));
            }
            // Writes through either Secure or Non-secure views must not stick.
            bus.write(secure_addr, w, 0xA5A5_5A5A);
            try std.testing.expectEqual(@as(u32, 0), bus.read(secure_addr, w));
            try std.testing.expectEqual(@as(u32, 0), bus.read(ns_addr, w));
            try std.testing.expectEqual(@as(?u32, 0), bus.peek(secure_addr, w));

            bus.write(ns_addr, w, 0xDEAD_BEEF);
            try std.testing.expectEqual(@as(u32, 0), bus.read(secure_addr, w));
            try std.testing.expectEqual(@as(u32, 0), bus.read(ns_addr, w));
            try std.testing.expectEqual(@as(?u32, 0), bus.peek(ns_addr, w));
        }
    }
    // No sparse unmodelled cells may be allocated for the reserved RSIP range.
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
}

test "RSIP aperture covers exact byte boundaries and leaves adjacent addresses untouched" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(rsip.block());

    try std.testing.expect(bus.blockFor(rsip.win_base - 4) == null);
    try std.testing.expect(bus.blockFor(rsip.win_base - 1) == null);
    try std.testing.expect(bus.blockFor(rsip.win_base) != null);
    try std.testing.expect(bus.blockFor(rsip.win_base + rsip.win_span - 1) != null);
    try std.testing.expect(bus.blockFor(rsip.win_base + rsip.win_span) == null);

    // Byte access at the final byte of the aperture reads 0 and ignores writes.
    const last_byte = rsip.win_base + rsip.win_span - 1;
    bus.write(last_byte, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), bus.read(last_byte, 1));
    try std.testing.expectEqual(@as(u32, 0), bus.read(last_byte + periph.ns_offset, 1));
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
}
