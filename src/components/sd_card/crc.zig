//! CRC16-CCITT (polynomial 0x1021, seeded zero), the checksum that follows a
//! data block on an SD card in SPI mode.
//!
//! Its own file because both directions need it and neither owns it: the card
//! stages one behind every block it hands out, and checks the one the host
//! sends behind every block it takes. Matches the firmware driver's
//! `ra8_sdmmc_spi_crc16`, so a block staged here validates there.
const std = @import("std");

/// The CCITT polynomial, the one the SD physical layer names for a data block.
pub const poly: u16 = 0x1021;

/// The top bit of the register, shifted out on every step.
const msb: u16 = 0x8000;

/// Slice-by-4 comptime CRC16-CCITT tables: breaks the 1-byte table lookup
/// loop-carried latency chain by folding 4 bytes per iteration.
const tables: [4][256]u16 = blk: {
    @setEvalBranchQuota(20_000);
    var t: [4][256]u16 = undefined;
    for (0..256) |i| {
        var crc: u16 = @as(u16, @intCast(i)) << 8;
        var bit: u8 = 0;
        while (bit < 8) : (bit += 1) {
            const carried = crc & msb != 0;
            crc <<= 1;
            if (carried) crc ^= poly;
        }
        t[0][i] = crc;
    }
    for (1..4) |s| {
        for (0..256) |i| {
            const prev = t[s - 1][i];
            t[s][i] = (prev << 8) ^ t[0][prev >> 8];
        }
    }
    break :blk t;
};

pub fn crc16(data: []const u8) u16 {
    var crc: u16 = 0;
    var i: usize = 0;
    while (i + 4 <= data.len) : (i += 4) {
        const b0: u8 = @as(u8, @truncate(crc >> 8)) ^ data[i];
        const b1: u8 = @as(u8, @truncate(crc)) ^ data[i + 1];
        crc = tables[3][b0] ^ tables[2][b1] ^ tables[1][data[i + 2]] ^ tables[0][data[i + 3]];
    }
    while (i < data.len) : (i += 1) {
        crc = (crc << 8) ^ tables[0][@as(u8, @truncate(crc >> 8)) ^ data[i]];
    }
    return crc;
}

test "an empty block checksums to zero" {
    try std.testing.expectEqual(@as(u16, 0), crc16(&.{}));
}

test "the check string gives the CCITT value the driver computes" {
    try std.testing.expectEqual(@as(u16, 0x31C3), crc16("123456789"));
}

test "a single zero byte still runs the polynomial" {
    try std.testing.expectEqual(@as(u16, 0), crc16(&.{0}));
    try std.testing.expectEqual(@as(u16, 0x1021), crc16(&.{ 0, 1 }));
}

test "one changed byte changes the checksum" {
    var block: [512]u8 = @splat(0);
    const clean = crc16(&block);
    block[100] = 0xA5;
    try std.testing.expect(clean != crc16(&block));
}

test "slice-by-4 crc16 matches bit-by-bit polynomial across lengths 0..515" {
    var block: [515]u8 = undefined;
    for (&block, 0..) |*b, i| {
        b.* = @truncate(i *% 73 +% 19);
    }
    for ([_]usize{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 63, 511, 512, 513, 515 }) |len| {
        var ref: u16 = 0;
        for (block[0..len]) |byte| {
            ref ^= @as(u16, byte) << 8;
            var bit: u8 = 0;
            while (bit < 8) : (bit += 1) {
                const carried = ref & msb != 0;
                ref <<= 1;
                if (carried) ref ^= poly;
            }
        }
        try std.testing.expectEqual(ref, crc16(block[0..len]));
    }
}
