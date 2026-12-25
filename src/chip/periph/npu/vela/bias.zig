//! The scale-and-bias records a Vela convolution reads, one per output
//! channel, from the region SCALE_REGION names.
//!
//! Each record is 10 bytes, packed exactly as Arm's Vela 3.12.0
//! (Apache-2.0) weight_compressor.py `encode_bias` writes it, low byte
//! first: a signed 40-bit bias in bytes 0 to 4, an unsigned 32-bit scale in
//! bytes 5 to 8, and a 6-bit shift in the low bits of byte 9. The top two
//! bits of byte 9 are always zero there; a record that sets them is not one
//! Vela wrote and is refused rather than decoded.
//!
//! This only unpacks the record. What the U55 does with the bias, scale and
//! shift (the accumulate, round and narrow) is the convolution's to model.
const std = @import("std");

/// Bytes per record.
pub const record_size: usize = 10;

/// One output channel's bias, scale and shift.
pub const Record = struct {
    bias: i40,
    scale: u32,
    shift: u6,
};

/// The record in `bytes`, or null when the two reserved bits are set.
pub fn decode(bytes: *const [record_size]u8) ?Record {
    if (bytes[9] & 0xC0 != 0) return null;
    return .{
        .bias = @bitCast(std.mem.readInt(u40, bytes[0..5], .little)),
        .scale = std.mem.readInt(u32, bytes[5..9], .little),
        .shift = @intCast(bytes[9] & 0x3F),
    };
}

/// Channel `channel`'s record in a run of records, or null past the end or
/// when that record is malformed.
pub fn at(records: []const u8, channel: usize) ?Record {
    const start = std.math.mul(usize, channel, record_size) catch return null;
    if (records.len < record_size or start > records.len - record_size) return null;
    return decode(records[start..][0..record_size]);
}

const test_bias = @This();

fn expectRecord(bytes: [10]u8, b: i40, scale: u32, shift: u6) !void {
    const record = test_bias.decode(&bytes).?;
    try std.testing.expectEqual(b, record.bias);
    try std.testing.expectEqual(scale, record.scale);
    try std.testing.expectEqual(shift, record.shift);
}

test "decode reads what encode_bias wrote" {
    try expectRecord(.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, 0, 0, 0);
    try expectRecord(.{ 210, 4, 0, 0, 0, 0, 0, 0, 64, 31 }, 1234, 0x4000_0000, 31);
    try expectRecord(.{ 31, 248, 255, 255, 255, 154, 121, 130, 90, 38 }, -2017, 0x5A82_799A, 38);
}

test "decode covers the ends of each field" {
    try expectRecord(.{ 255, 255, 255, 255, 255, 255, 255, 255, 255, 63 }, -1, 0xFFFF_FFFF, 63);
    try expectRecord(.{ 0, 0, 0, 0, 128, 1, 0, 0, 0, 0 }, -(1 << 39), 1, 0);
    try expectRecord(.{ 255, 255, 255, 255, 127, 120, 86, 52, 18, 40 }, (1 << 39) - 1, 0x1234_5678, 40);
}

test "a record with the reserved bits set is refused" {
    const bytes = [10]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x40 };
    try std.testing.expect(test_bias.decode(&bytes) == null);
}

test "at picks one channel's record and stops at the end" {
    const records = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } ++ [_]u8{ 210, 4, 0, 0, 0, 0, 0, 0, 64, 31 };
    try std.testing.expectEqual(@as(i40, 1234), test_bias.at(&records, 1).?.bias);
    try std.testing.expect(test_bias.at(&records, 2) == null);
    try std.testing.expect(test_bias.at(records[0..15], 1) == null);
}
