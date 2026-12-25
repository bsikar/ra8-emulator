//! Tests for src/chip/periph/rsip.zig: observable unmodelled RSIP-E50D aperture.
const std = @import("std");
const ra8 = @import("ra8");

const periph = ra8.chip.periph.registry;
const periph_list = ra8.session.periph_list;
const rsip = ra8.chip.periph.rsip;

test "RSIP aperture geometry matches 0x403B0000..0x403B0FFF with no synthetic register map" {
    try std.testing.expectEqual(@as(u32, 0x403B_0000), rsip.win_base);
    try std.testing.expectEqual(@as(u32, 0x1000), rsip.win_span);
    var unit = rsip.Rsip.init();
    const blk = unit.block();
    try std.testing.expectEqualStrings("RSIP", blk.name);
    try std.testing.expectEqual(rsip.win_base, blk.base);
    try std.testing.expectEqual(rsip.win_span, blk.size);
    try std.testing.expect(blk.repeatFn == null);
    try std.testing.expect(blk.unmodelled);
    try std.testing.expect(blk.faultFn != null);
    try std.testing.expect(periph_list.registers("RSIP") == null);
}

test "RSIP reads return zero and record every Secure and NS access without alternating" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = rsip.Rsip.init();
    try unit.attach(&bus);

    const offsets = [_]u32{ 0x000, 0x004, 0x008, 0x010, 0x080, 0x100, 0x800, 0xFFC };
    const widths = [_]u3{ 1, 2, 4 };
    for (offsets) |offset| {
        const secure_addr = rsip.win_base + offset;
        const ns_addr = secure_addr + periph.ns_offset;
        for (widths) |w| {
            // Repeated reads stay zero and never alternate to all-ones.
            for (0..4) |_| {
                try std.testing.expectEqual(@as(u32, 0), bus.read(secure_addr, w));
                try std.testing.expectEqual(@as(u32, 0), bus.read(ns_addr, w));
                try std.testing.expectEqual(@as(?u32, 0), bus.peek(secure_addr, w));
                try std.testing.expectEqual(@as(?u32, 0), bus.peek(ns_addr, w));
            }
            // Writes through either Secure or Non-secure views do not stick.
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
    // No sparse shadow cells or false modelled counts may be recorded.
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
    try std.testing.expectEqual(@as(u64, 0), bus.counters.modelled);
    try std.testing.expect(unit.contractViolation());
    try std.testing.expectEqual(@as(u64, 288), unit.reads);
    try std.testing.expectEqual(@as(u64, 48), unit.writes);
    try std.testing.expectEqual(@as(u64, 144), unit.ns_reads);
    try std.testing.expectEqual(@as(u64, 24), unit.ns_writes);
    try std.testing.expectEqual(@as(u64, offsets.len), unit.distinctOffsets());
    try std.testing.expectEqual(@as(?*const rsip.Rsip, &unit), rsip.fromBlock(bus.blockFor(rsip.win_base).?.*));
}

test "RSIP aperture covers exact byte boundaries and leaves adjacent addresses untouched" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = rsip.Rsip.init();
    try unit.attach(&bus);

    try std.testing.expect(bus.blockFor(rsip.win_base - 4) == null);
    try std.testing.expect(bus.blockFor(rsip.win_base - 1) == null);
    try std.testing.expect(bus.blockFor(rsip.win_base) != null);
    try std.testing.expect(bus.blockFor(rsip.win_base + rsip.win_span - 1) != null);
    try std.testing.expect(bus.blockFor(rsip.win_base + rsip.win_span) == null);

    // Byte access at the final byte reads 0, ignores writes, and records telemetry.
    const last_byte = rsip.win_base + rsip.win_span - 1;
    bus.write(last_byte, 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), bus.read(last_byte, 1));
    try std.testing.expectEqual(@as(u32, 0), bus.read(last_byte + periph.ns_offset, 1));
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
    try std.testing.expectEqual(@as(u64, 0), bus.counters.modelled);
    try std.testing.expectEqual(@as(u64, 2), unit.reads);
    try std.testing.expectEqual(@as(u64, 1), unit.writes);
    try std.testing.expectEqual(@as(u64, 1), unit.ns_reads);
    try std.testing.expectEqual(@as(u64, 0), unit.ns_writes);
}
