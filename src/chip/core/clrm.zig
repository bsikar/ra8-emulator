//! Armv8.1-M CLRM: clear a list of general registers and the APSR flags.
//!
//! The CMSE entry stub a compiler emits for a cmse_nonsecure_entry function
//! ends with `vscclrm` then `clrm {r1, r2, r3, ip, APSR}`, so no Secure value
//! leaks back to the Non-Secure caller. An Armv8.0-M model rejects CLRM as an
//! invalid instruction, which stopped the TrustZone examples on their first
//! Non-Secure to Secure call. This file knows the encoding only; the Zig core runs it in
//! src/chip/core/cpu/ops/clrm.zig.
//!
//! Encoding T1: hw1 0xE89F, hw2 = P M 0 register_list. Bits 0..12 name r0 to
//! r12, bit 14 names LR and bit 15 names the APSR. Bit 13 (SP) must be clear
//! and an empty list is UNPREDICTABLE, so both are left to the core to fault.

const std = @import("std");

pub const width: u32 = 4;
pub const first_half: u16 = 0xE89F;
pub const apsr_bit: u16 = 1 << 15;
pub const lr_bit: u16 = 1 << 14;
const sp_bit: u16 = 1 << 13;

pub const Instruction = struct {
    /// Bits 0..12 for r0..r12 and bit 14 for LR, in register order.
    registers: u16,
    apsr: bool,

    /// Whether general register `index` (0..14) is cleared.
    pub fn clears(self: Instruction, index: u4) bool {
        if (index == 13 or index == 15) return false;
        return self.registers & (@as(u16, 1) << index) != 0;
    }
};

pub fn decode(hw1: u16, hw2: u16) ?Instruction {
    if (hw1 != first_half) return null;
    if (hw2 & sp_bit != 0) return null;
    if (hw2 == 0) return null;
    return .{ .registers = hw2 & ~apsr_bit, .apsr = hw2 & apsr_bit != 0 };
}

/// The APSR with N, Z, C, V, Q and GE cleared, as CLRM leaves it. The rest
/// of xPSR (exception number, execution state) is not the APSR and stays.
fn clearedApsr(apsr: u32) u32 {
    return apsr & ~@as(u32, 0xF80F_0000);
}

/// How often the run needed the hook, reported like the selects next door.
pub const Clears = struct {
    stepped: usize = 0,

    pub fn quiet(self: Clears) bool {
        return self.stepped == 0;
    }
};

const clrm = @This();

const base: u32 = 0x2200_0000;

/// movs r1, #5 / cmp r1, r1 / clrm {r1, r2, r3, ip, APSR} / bkpt.
/// The clrm is the one tz_nsc_cgc_usb's CMSE entry stub runs, assembled by
/// arm-none-eabi-as 13.3.rel1 for armv8.1-m.main.
const clear_stub = [_]u8{
    0x05, 0x21, //             2105       movs r1, #5
    0x89, 0x42, //             4289       cmp r1, r1
    0x9F, 0xE8, 0x0E, 0x90, // e89f 900e  clrm {r1, r2, r3, ip, APSR}
    0x00, 0xBE, //             be00       bkpt
};

test "decode reads the stub's list and refuses what is not CLRM" {
    const found = clrm.decode(0xE89F, 0x900E).?;
    try std.testing.expect(found.apsr);
    try std.testing.expect(found.clears(1) and found.clears(2) and found.clears(3) and found.clears(12));
    try std.testing.expect(!found.clears(0) and !found.clears(14));
    try std.testing.expect(clrm.decode(0xE89F, 0x4000).?.clears(14));
    try std.testing.expectEqual(@as(?clrm.Instruction, null), clrm.decode(0xE89E, 0x900E));
    try std.testing.expectEqual(@as(?clrm.Instruction, null), clrm.decode(0xE89F, 0x2001));
    try std.testing.expectEqual(@as(?clrm.Instruction, null), clrm.decode(0xE89F, 0x0000));
}

test "clearedApsr drops the flags and keeps the rest of xPSR" {
    try std.testing.expectEqual(@as(u32, 0x0100_0010), clrm.clearedApsr(0xF90F_0010));
}
