//! Whether a Thumb instruction is a call, from its bytes alone.
//!
//! A step over needs exactly one fact about the instruction it starts on:
//! does it call. The driver already has the bytes in hand when it feeds the
//! stop machine, so the answer is read here, without a disassembler.
//!
//! Three encodings call on Armv8-M: BL and BLX with an immediate (32-bit),
//! and BLX with a register (16-bit). Everything else, branches included, is
//! not a call and a step over it is a single step.
const std = @import("std");

pub const encoding = struct {
    /// The first halfword of every 32-bit BL and BLX(imm): 11110 S imm10.
    pub const bl_prefix_mask: u16 = 0xF800;
    pub const bl_prefix: u16 = 0xF000;
    /// The second halfword of BL: 11 J1 1 J2 imm11.
    pub const bl_suffix_mask: u16 = 0xD000;
    pub const bl_suffix: u16 = 0xD000;
    /// The second halfword of BLX(imm): 11 J1 0 J2 imm10H 0.
    pub const blx_imm_suffix_mask: u16 = 0xD001;
    pub const blx_imm_suffix: u16 = 0xC000;
    /// BLX Rm: 0100 0111 1 Rm 000.
    pub const blx_reg_mask: u16 = 0xFF87;
    pub const blx_reg: u16 = 0x4780;
};

/// Whether the instruction in `bytes` is a call. `bytes` holds the
/// instruction as fetched, little-endian, two or four bytes long.
pub fn isCall(bytes: []const u8) bool {
    if (bytes.len < 2) return false;
    const first = std.mem.readInt(u16, bytes[0..2], .little);
    if (first & encoding.blx_reg_mask == encoding.blx_reg) return true;
    if (bytes.len < 4) return false;
    if (first & encoding.bl_prefix_mask != encoding.bl_prefix) return false;
    const second = std.mem.readInt(u16, bytes[2..4], .little);
    if (second & encoding.bl_suffix_mask == encoding.bl_suffix) return true;
    return second & encoding.blx_imm_suffix_mask == encoding.blx_imm_suffix;
}

const test_self = @This();

const call_decode = test_self;

test "BL is a call" {
    try std.testing.expect(call_decode.isCall(&.{ 0x00, 0xF0, 0x0C, 0xF8 }));
}

test "a backwards BL is a call" {
    try std.testing.expect(call_decode.isCall(&.{ 0xFF, 0xF7, 0xFE, 0xFF }));
}

test "BLX with an immediate is a call" {
    try std.testing.expect(call_decode.isCall(&.{ 0x00, 0xF0, 0x00, 0xE8 }));
}

test "BLX with a register is a call" {
    try std.testing.expect(call_decode.isCall(&.{ 0x98, 0x47 }));
}

test "BX LR is a return, not a call" {
    try std.testing.expect(!call_decode.isCall(&.{ 0x70, 0x47 }));
}

test "a 32-bit B.W shares BL's prefix and is not a call" {
    try std.testing.expect(!call_decode.isCall(&.{ 0x00, 0xF0, 0x00, 0xB8 }));
}

test "a NOP is not a call" {
    try std.testing.expect(!call_decode.isCall(&.{ 0x00, 0xBF }));
}

test "a short read is not a call" {
    try std.testing.expect(!call_decode.isCall(&.{0x00}));
    try std.testing.expect(!call_decode.isCall(&.{ 0x00, 0xF0 }));
}
