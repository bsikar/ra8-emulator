//! Memory-mapped XSPI0/XSPI1 CS0/CS1 XIP read helper, optionally decrypting
//! bytes through DOTF AES-CTR when the active DOTF conversion region covers
//! the addressed XSPI line.
const std = @import("std");

const dotf = @import("../dotf/dotf.zig");
const nor = @import("nor.zig");

pub const xspi0_cs0_base: u32 = 0x8000_0000;
pub const xspi0_cs1_base: u32 = 0x9000_0000;
pub const xspi0_cs_span: u32 = 0x1000_0000;

pub const xspi1_cs0_base: u32 = 0x7000_0000;
pub const xspi1_cs1_base: u32 = 0x7800_0000;
pub const xspi1_cs_span: u32 = 0x0800_0000;

pub fn csBase(channel: usize, cs: u1) u32 {
    if (channel == 0) return if (cs == 0) xspi0_cs0_base else xspi0_cs1_base;
    return if (cs == 0) xspi1_cs0_base else xspi1_cs1_base;
}

pub fn csSpan(channel: usize) u32 {
    return if (channel == 0) xspi0_cs_span else xspi1_cs_span;
}

/// Read `width` bytes (1, 2, or 4) from NOR at `address - base`, applying
/// DOTF AES-CTR decryption when `cipher` is wired and covers `address`.
pub fn readWord(
    part: ?nor.Nor,
    cipher: ?*const dotf.Dotf,
    dotf_channel: usize,
    base: u32,
    address: u32,
    width: u3,
) u32 {
    const count: usize = switch (width) {
        1, 2, 4 => width,
        else => 0,
    };
    if (count == 0) return 0;
    var bytes = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF };
    const offset = address -% base;
    if (part) |flash| {
        const cap = flash.capacity();
        for (0..count) |i| {
            const at = @as(u64, offset) + i;
            if (at < cap) bytes[i] = flash.byte(@intCast(at));
        }
    }
    if (cipher) |unit| {
        unit.decryptXip(dotf_channel, address, bytes[0..count]);
    }
    var out: u32 = 0;
    for (0..count) |i| {
        out |= @as(u32, bytes[i]) << @intCast(i * 8);
    }
    return out;
}

test "csBase and csSpan match RA8 XSPI0/XSPI1 CS0/CS1 apertures" {
    try std.testing.expectEqual(@as(u32, 0x8000_0000), csBase(0, 0));
    try std.testing.expectEqual(@as(u32, 0x9000_0000), csBase(0, 1));
    try std.testing.expectEqual(@as(u32, 0x7000_0000), csBase(1, 0));
    try std.testing.expectEqual(@as(u32, 0x7800_0000), csBase(1, 1));
}
